## Route leases over a binding that `connect_remote` gave (logos-sdk-common
## docs/ROUTE-LEASE.md R11, R12), over the mocks of `support/leasemock`, in a plain and in
## a confined instance: a lease ends with its admission or with the binding's release, its
## consumer hears the same in the same order either way, and the binding is given back
## once, after everything over it.

import std/[atomics, os, strutils, typedthreads]
import unittest2
import chronos/[asyncloop, timer]
import logos_sdk/codegen/[confinedrt, consumert, kitrt]
import logos_sdk/kit/remotereg
import logos_sdk_common/testing/kitruntime
import ./support/leaseinstance

when defined(posix):
  import logos_sdk_common/testing/freshthread # a thread that C made: POSIX only

const
  Enrolled = @[0xa0'u8]
    ## an endpoint without `admission`: Mutual Runtime Enrollment. The mock reads none.
  Admitted = @[
    0xa1'u8, 0x69, 0x61, 0x64, 0x6d, 0x69, 0x73, 0x73, 0x69, 0x6f, 0x6e, 0xa0
  ] ## {"admission": {}}: Open Admission
  Denied = "NOT_AUTHORISED"
  Gone = "NOT_READY"

type
  S = ptr Seen

  Remote = object ## A consumer connected to `far`.
    confined: bool
    endpoint: seq[byte]
    far, near: ptr MockRc
    inst: Instance ## a confined one
    ctx: ptr LogosModuleContext ## a plain one
    services: ModuleServices
    binding: RemoteBinding
    s: S

var
  plainServices: ModuleServices
  plainOwn: tuple[fn: Step, seen: S] ## for a plain module's own destroy
  bindings: array[2, RemoteBinding] ## for the callbacks: the last one made

template soon(cond: untyped): bool =
  eventually(
    proc(): bool =
      {.cast(gcsafe).}:
        cond
  )

proc createPlain(
    init: ModuleInit
): Result[pointer, InvocationFailure] {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    plainServices = init.services
  ok(cast[pointer](1))

proc disposePlain(p: pointer) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    if plainOwn.fn != nil:
      plainOwn.fn(plainOwn.seen)

proc noteFar(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
  if what == "close_route" or what == "release":
    cast[S](rc.hookUser).note(what)

proc connect(r: var Remote) =
  r.binding = connectRemote(r.services, r.endpoint, rcSchema().root).expect("a binding")
  {.cast(gcsafe).}:
    bindings[ord(r.confined)] = r.binding

proc bindingOf(s: S): RemoteBinding =
  {.cast(gcsafe).}:
    bindings[ord(s.gate.load)]

proc remote(confined: bool, admission = true): Remote =
  failures.store(0)
  result.confined = confined
  result.far = newMock()
  result.near = newMock()
  result.near.peer = result.far
  result.endpoint = (if admission: Admitted else: Enrolled)
  if confined:
    result.inst = newInstance(result.near)
    result.services = result.inst.services
  else:
    var inp = kitruntime.input()
    inp.runtimeControl = addr result.near.binding
    doAssert int(kitInit(addr inp, addr result.ctx, false, createPlain).code) == 0
    result.services = plainServices
  result.s = newSeen(result.far)
  result.s.gate.store(confined)
  result.inst.seen = result.s
  result.far.hookUser = result.s
  result.far.hook = noteFar
  result.connect()
  result.s.set = newRouteSet(result.binding).expect("a set")

proc within(r: Remote, fn: Step) =
  ## Where the module's code runs.
  if r.confined:
    r.inst.run(fn)
  else:
    fn(r.s)

proc use(s: S) {.async: (raises: [CancelledError]).} =
  let r = await s.lease.invokeAsync(MeterReadRequest(channel: 1))
  s.got.store(
    if r.isOk:
      0
    else:
      ord(r.unsafeError.code)
  )

proc use(r: Remote): int =
  ## The code of one call.
  if r.confined:
    r.inst.runAsync(use)
    r.inst.settle()
    r.s.got.load
  else:
    let a = r.s.lease.invoke(MeterReadRequest(channel: 1))
    if a.isOk:
      0
    else:
      ord(a.error.code)

proc open(r: Remote) =
  ## A lease with a route, that carries one subscription.
  discard leaseOn(r.s.set, r.far, r.s, twoClocks = true)
  check r.use() == 0
  r.within(
    proc(s: S) {.nimcall, gcsafe, raises: [].} =
      must s.lease.subscribe(MeterChangedEvent, seenEvent, seenSubEnd, seenInvalid, s).isOk
  )

proc asked(r: Remote): int =
  r.far.renews.load + r.far.establishes.load

proc done(r: var Remote, own: Step = nil) =
  ## The instance's stop: whatever is left ends, once, and last the binding. `own` is the
  ## module's own destroy.
  if r.confined:
    r.inst.destroy(own) # nothing, when the test has done it
  else:
    plainOwn = (own, r.s)
    kitDestroy(r.ctx, disposePlain)
  check r.far.releases.load == r.near.connects.load
  check r.far.late.load == 0
  for k in 0 ..< r.far.made.load:
    check r.far.handles[k].releases.load == 1
    check r.far.handles[k].lateUses.load == 0
  for k in 0 ..< r.far.prepared.load:
    check r.far.calls[k].released.load
  check failures.load == 0

var inOwnEnd: Atomic[bool]

proc endsSlowly(s: S) {.nimcall, gcsafe, raises: [].} =
  inOwnEnd.store(true)
  sleep(50) # longer than a lease's end takes that does not wait
  s.note("its handler is over")

proc endOwn(h: ptr MockHandle) {.thread.} =
  h.endSubscriptions(ecTimeout)

suite "route lease over a remote binding: the admission's end (ROUTE-LEASE R11)":
  test "no clock ends the lease: it goes on for as long as the Runtime renews the route":
    # The Runtimes refresh their decisions by themselves [SPEC INTERFACE l.3947].
    for confined in [false, true]:
      var r = remote(confined)
      r.open()
      for n in 1'u64 .. 20:
        r.far.wall.store(T0 + n * (Validity - 1_000))
        check r.use() == 0
        check r.s.lease.expiresAt == Opt.some(T0 + n * (Validity - 1_000) + Validity)
      check r.far.renews.load == 20 and r.far.establishes.load == 1
      check r.far.made.load == 1 and r.s.told.len == 0
      r.done()

  test "told once, in order, and nothing is asked after it":
    for confined in [false, true]:
      var r = remote(confined)
      r.open()
      r.far.endAdmission()
      check r.use() == ord(ecNotAuthorised)
      let before = r.asked
      for _ in 0 ..< 3:
        check r.use() == ord(ecNotAuthorised)
      check r.s.told == @["subscription " & Denied, "lease " & Denied]
      r.within(
        proc(s: S) {.nimcall, gcsafe, raises: [].} =
          must s.lease.isDone
          must s.lease.handle().error.code == ecNotAuthorised
          must s.lease.renewIfDue().error.code == ecNotAuthorised
          must s.lease.leftMs.isNone
          must s.lease.subscribe(MeterChangedEvent, seenEvent, user = s).error.code ==
            ecNotAuthorised
      )
      check r.asked == before
      # Its route is still the Runtime's until the lease closes.
      check r.far.closes.load == 0
      r.within(
        proc(s: S) {.nimcall, gcsafe, raises: [].} =
          must s.lease.close().isOk
      )
      check soon(r.far.closes.load == 1)
      r.done()
      check r.s.ended.load == 1 and r.s.subEnded.load == 1

  test "after an end handler that runs already, of the subscription's own end":
    var r = remote(confined = false)
    r.open()
    r.s.inSubEnd = endsSlowly
    inOwnEnd.store(false)
    var t: Thread[ptr MockHandle]
    createThread(t, endOwn, addr r.far.handles[0])
    check soon(inOwnEnd.load)
    r.far.endAdmission()
    check r.use() == ord(ecNotAuthorised)
    check soon(r.s.ended.load == 1)
    joinThread(t)
    check r.s.told == @[
      "subscription TIMEOUT", "its handler is over", "lease " & Denied
    ]
    r.done()
    check r.s.subEnded.load == 1

  test "before it, when renewal and open are refused and the handle ended":
    for confined in [false, true]:
      for admission in [true, false]:
        var r = remote(confined, admission)
        r.open()
        r.far.revoked[1].store(true)
        r.far.handles[0].addr.endHandle(ecNotAuthorised)
        r.far.establishCode.store(int32(ord(ecNotAuthorised)))
        check r.use() == ord(ecNotAuthorised)
        if admission:
          check r.s.told == @["subscription " & Denied, "lease " & Denied]
          let before = r.asked
          check r.use() == ord(ecNotAuthorised)
          check r.asked == before
        else:
          # Under Mutual Runtime Enrollment there is none to end: the next use tries.
          check r.s.told.len == 0
          r.far.establishCode.store(0)
          check r.use() == 0
        r.done()

  test "two refusals alone end nothing":
    for confined in [false, true]:
      var r = remote(confined)
      r.open()
      r.far.wall.store(T0 + Validity + 1)
      r.far.establishCode.store(int32(ord(ecNotAuthorised)))
      check r.use() == ord(ecNotAuthorised)
      check r.s.told.len == 0
      r.far.establishCode.store(0)
      check r.use() == 0
      check r.s.lease.routeId == "route-2"
      r.done()

suite "route lease over a remote binding: the release (ROUTE-LEASE R11)":
  test "closes the route, tells, then gives the binding back":
    for confined in [false, true]:
      var r = remote(confined)
      r.open()
      let before = r.asked
      check release(r.binding).isOk # off the module thread it may wait
      check r.s.told ==
        @["close_route", "subscription " & Gone, "lease " & Gone, "release"]
      check r.use() == ord(ecNotReady)
      check r.asked == before
      check newLease(r.s.set, rcSchema().root, Schema).error.code == ecNotReady
      check newRouteSet(r.binding).error.code == ecNotReady
      check release(r.binding).error.code == ecNotReady
      r.within(
        proc(s: S) {.nimcall, gcsafe, raises: [].} =
          must s.set.close().isOk
      )
      r.done()
      check r.far.closes.load == 1

  test "in the background of a confined module, with the same order":
    var r = remote(true)
    r.open()
    r.inst.runAsync(
      proc(s: S) {.async: (raises: [CancelledError]).} =
        let f = s.bindingOf.releaseAsync()
        # Refused at once, though nothing has ended yet.
        must s.lease.handle().error.code == ecNotReady
        must (await f).isOk
        s.note("done")
        must (await s.bindingOf.releaseAsync()).error.code == ecNotReady
    )
    check r.s.told ==
      @["close_route", "subscription " & Gone, "lease " & Gone, "release", "done"]
    r.done()

  test "is refused inside each of its callbacks, with nothing changed":
    for confined in [false, true]:
      var r = remote(confined)
      r.open()
      proc tryRelease(s: S) {.nimcall, gcsafe, raises: [].} =
        let a = release(s.bindingOf)
        s.invalid += (if a.isErr and a.unsafeError.code == ecNotReady: 1 else: 100)

      r.s.inEvent = tryRelease
      r.s.inReplaced = tryRelease
      r.s.inSubEnd = tryRelease
      r.s.inEnd = tryRelease
      r.far.publish(1)
      check soon(r.s.invalid.load == 1)
      r.within(
        proc(s: S) {.nimcall, gcsafe, raises: [].} =
          discard s.lease.handleInstead(s.lease.handle().get(nil))
      )
      check soon(r.s.invalid.load == 2)
      check r.use() == 0
      r.far.endAdmission()
      check r.use() == ord(ecNotAuthorised)
      check r.s.invalid.load == 4
      check r.far.releases.load == 0
      check release(r.binding).isOk
      check r.far.releases.load == 1
      r.done()

  test "both origins of an end let a callback close the lease, which stops the rest":
    for confined in [false, true]:
      for byRelease in [false, true]:
        for inSub in [false, true]:
          var r = remote(confined)
          r.open()
          proc closeIt(s: S) {.nimcall, gcsafe, raises: [].} =
            must s.lease.close().isOk

          if inSub:
            r.s.inSubEnd = closeIt
          else:
            r.s.inEnd = closeIt
          let code = if byRelease: Gone else: Denied
          if byRelease:
            check release(r.binding).isOk
          else:
            r.far.endAdmission()
            check r.use() == ord(ecNotAuthorised)
          var ends: seq[string]
          for x in r.s.told:
            if x != "close_route" and x != "release":
              ends.add x
          check ends == (
            if inSub: @["subscription " & code]
            else: @["subscription " & code, "lease " & code]
          )
          check soon(r.far.closes.load == 1)
          r.done()
          check r.far.closes.load == 1

  test "an end callback may begin the release in the background":
    var r = remote(true)
    r.open()
    r.s.inEnd = proc(s: S) {.nimcall, gcsafe, raises: [].} =
      proc go(s: S) {.async: (raises: []).} =
        must (await s.bindingOf.releaseAsync()).isOk
        s.note("done")

      asyncSpawn go(s)
    r.far.endAdmission()
    check r.use() == ord(ecNotAuthorised)
    check soon(r.s.told.len == 5)
    check r.s.told ==
      @["subscription " & Denied, "lease " & Denied, "close_route", "release", "done"]
    r.done()

  test "waits for an open on its way, and closes that route":
    for confined in [false, true]:
      var r = remote(confined)
      discard leaseOn(r.s.set, r.far, r.s, twoClocks = true)
      r.far.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
        noteFar(rc, what)
        if what == "establish_route":
          cast[S](rc.hookUser).invalid.store(1)
          discard eventually(
            proc(): bool =
              rc.late.load < 0
          )
      var t: Thread[S]
      proc opener(s: S) {.thread.} =
        kitEnter()
        must s.lease.invoke(MeterReadRequest(channel: 1)).error.code == ecNotReady

      if confined:
        r.far.manual.store(true)
        r.within(
          proc(s: S) {.nimcall, gcsafe, raises: [].} =
            discard s.lease.handle()
        )
        check r.far.pending("establish_route") != nil
      else:
        createThread(t, opener, r.s)
        check soon(r.s.invalid.load == 1)
      var rel: Thread[RemoteBinding]
      proc releaser(b: RemoteBinding) {.thread.} =
        kitEnter()
        must release(b).isOk

      createThread(rel, releaser, r.binding)
      check soon(isReleased(r.binding))
      sleep(30)
      check r.far.releases.load == 0
      r.far.late.store(-1) # opens the hook
      if confined:
        r.far.manual.store(false)
        r.far.pending("establish_route").finish()
      else:
        joinThread(t)
      joinThread(rel)
      r.far.late += 1
      check r.s.told == @["close_route", "lease " & Gone, "release"]
      check r.far.made.load == 0
      r.done()

  test "waits for a set that another thread closes, with its lease's route still open":
    var r = remote(confined = false)
    r.open()
    r.far.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      noteFar(rc, what)
      if what == "route release" and cast[S](rc.hookUser).invalid.exchange(1) == 0:
        # In the lease's close, before its route's: the binding's release may overtake it.
        for _ in 0 ..< 150:
          if rc.releases.load == 0:
            sleep(2)
    var t: Thread[S]
    proc closer(s: S) {.thread.} =
      kitEnter()
      must s.set.close().isOk

    createThread(t, closer, r.s)
    check soon(r.s.invalid.load == 1)
    check release(r.binding).isOk
    joinThread(t)
    check r.s.told == @["close_route", "release"]
    r.done()
    check r.far.closes.load == 1

  test "waits for what a set that its module's thread closed has left":
    for opening in [false, true]:
      var r = remote(true)
      if opening:
        discard leaseOn(r.s.set, r.far, r.s, twoClocks = true)
      else:
        r.open()
      r.far.manual.store(true)
      if opening:
        r.within(
          proc(s: S) {.nimcall, gcsafe, raises: [].} =
            discard s.lease.handle()
        )
      r.within(
        proc(s: S) {.nimcall, gcsafe, raises: [].} =
          must s.set.close().isOk
      )
      let owed = r.far.pending(if opening: "establish_route" else: "close_route")
      check owed != nil
      var rel: Thread[RemoteBinding]
      proc releaser(b: RemoteBinding) {.thread.} =
        kitEnter()
        must release(b).isOk

      createThread(rel, releaser, r.binding)
      check soon(isReleased(r.binding))
      sleep(50)
      check r.far.releases.load == 0
      r.far.manual.store(false)
      if owed != nil:
        owed.finish()
      joinThread(rel)
      check r.s.told == @["close_route", "release"]
      r.done()
      check r.far.closes.load == 1

  test "beside a close of its set: each does its part once, and neither uses freed memory":
    # The more leases, the longer the close looks whether it runs in a callback of one.
    var r: Remote
    proc closer(s: S) {.thread.} =
      kitEnter()
      s.got += 1
      while s.got.load < 2:
        discard
      for _ in 0 ..< s.invalid.load * 40:
        cpuRelax()
      must s.set.close().isOk

    for round in 0 ..< 120:
      r = remote(confined = false)
      for _ in 0 ..< 150:
        quietLease(r.s.set, r.far)
      r.open()
      r.s.invalid.store(round mod 60)
      r.s.got.store(0)
      var t: Thread[S]
      createThread(t, closer, r.s)
      while r.s.got.load == 0:
        discard
      r.s.got += 1
      check release(r.binding).isOk
      joinThread(t)
      check r.far.closes.load == 1
      check r.s.told[^1] == "release"
      r.done()

  test "from inside the close of its set it is refused, and does not wait for that one":
    var r = remote(confined = false)
    r.open()
    r.far.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      noteFar(rc, what)
      if what == "close_route":
        let s = cast[S](rc.hookUser)
        let e = release(s.bindingOf)
        s.got.store(
          if e.isErr:
            ord(e.unsafeError.code)
          else:
            0
        )
    check r.s.set.close().isOk
    check r.s.got.load == ord(ecNotReady)
    check r.far.releases.load == 0
    check release(r.binding).isOk
    check r.s.told == @["close_route", "release"]
    r.done()

  test "a connect waits for a release that still runs in the background":
    var r = remote(true)
    r.open()
    r.far.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      noteFar(rc, what)
      if what == "release":
        discard eventually(
          proc(): bool =
            cast[S](rc.hookUser).invalid.load == 1
        )
    let back = r.inst.start(
      proc(s: S) {.async: (raises: [CancelledError]).} =
        must (await s.bindingOf.releaseAsync()).isOk
    )
    check soon(isReleased(r.binding))
    var t: Thread[ptr Remote]
    proc connects(r: ptr Remote) {.thread.} =
      kitEnter()
      {.cast(gcsafe).}:
        must connectRemote(r.services, r.endpoint, rcSchema().root).isOk
        must r.far.releases.load == 1

    let first = r.near.connects.load
    createThread(t, connects, addr r)
    sleep(50)
    check r.near.connects.load == first
    r.s.invalid.store(1)
    joinThread(t)
    check back.ended
    r.far.hook = nil
    r.far.releases.store(0) # the second binding is the mock's own again
    if r.confined:
      r.inst.destroy()
    check r.far.releases.load == 1
    check failures.load == 0

  test "the instance's stop releases what nobody did, and tells nothing":
    for confined in [false, true]:
      var r = remote(confined)
      r.open()
      r.far.publish(1)
      if confined:
        r.inst.settle()
      r.done()
      check r.s.ended.load == 0 and r.s.subEnded.load == 0
      check r.s.told[^1] == "release"
      check r.s.count == 1

# One set, many leases ---------------------------------------------------------------------

type Worker = object
  r: ptr Remote
  seen: S
  lease: RouteLease
  stop: ptr Atomic[bool]
  bad, served, over: ptr Atomic[int]

proc work(w: ptr Worker) =
  while not w.stop[].load:
    let a = w.lease.invoke(MeterReadRequest(channel: 1))
    if a.isOk:
      w.served[] += 1
    elif a.unsafeError.code == ecNotReady and isReleased(w.r.binding):
      w.over[] += 1
      return
    else:
      w.bad[] += 1

proc nimWorker(w: ptr Worker) {.thread.} =
  kitEnter()
  {.cast(gcsafe).}:
    w.work()

when defined(posix):
  proc foreignWorker(arg: pointer) {.cdecl, gcsafe, raises: [].} =
    ## On a thread that the Nim runtime did not make.
    kitEnter()
    {.cast(gcsafe).}:
      cast[ptr Worker](arg).work()

  proc lastWorker(w: ptr Worker) {.thread.} =
    must onFreshThread(foreignWorker, w) # which waits for it

else:
  const lastWorker = nimWorker

type Closes = object
  s: S
  release: bool
  after: ptr Atomic[int] ## 1: the handler was over at the return; 2: it was not

var ownSub: LeaseSubscription

proc ends(w: Closes) {.thread.} =
  kitEnter()
  {.cast(gcsafe).}:
    if w.release:
      discard release(bindingOf(w.s))
    else:
      discard w.s.set.close()
  w.after[].store(if w.s.invalid.load == 2: 1 else: 2)

proc leavesFirst(s: S) {.nimcall, gcsafe, raises: [].} =
  ## A handler that is done with its subscription, and then goes on for a while.
  {.cast(gcsafe).}:
    must ownSub.unsubscribe().isOk
    must ownSub.unsubscribe().isErr
  s.invalid.store(1)
  s.awaitGate()
  s.invalid.store(2)

# On a thread that C made --------------------------------------------------------------------

when defined(posix):
  const
    OutOfReach = "the meter is out of reach, and so is the one beside it"
    Calls = 200

  type OnC = object
    s: S
    calls: array[Calls, ptr MockCall]
    intact, before, after: int

  var kept {.threadvar.}: seq[string]

  proc useMemory() =
    ## What the collector takes for free is somebody else's after this.
    GC_fullCollect()
    for _ in 0 ..< 50:
      kept.add repeat('k', OutOfReach.len)

  proc usesLease(arg: pointer) {.lcnCallback.} =
    ## A callback of the module's that C runs, with what it needs in its own frame.
    let o = cast[ptr OnC](arg)
    var held: array[4, string]
    for i in 0 ..< held.len:
      held[i] = repeat('t', OutOfReach.len)
    for _ in 0 ..< 10:
      must o.s.lease.invoke(MeterReadRequest(channel: 1)).isOk
      useMemory()
      var same = 0
      for x in held:
        if x == repeat('t', OutOfReach.len):
          inc same
      if same == held.len:
        inc o.intact
    kept = @[] # under ORC nobody else frees it on a thread that C made

  proc hearsFailure(
      r: Result[MeterReadResponse, InvocationFailure], user: pointer
  ) {.nimcall, gcsafe, raises: [].} =
    ## Measures from in here: a second entry of the library beside the callback would tell
    ## the collector of more of the stack.
    let o = cast[ptr OnC](user)
    if r.isErr and r.unsafeError.message == Opt.some(OutOfReach):
      inc o.intact
    if o.intact in [Calls div 2, Calls]:
      GC_fullCollect()
      o.before = o.after
      o.after = getOccupiedMem()

  proc failsCalls(
      arg: pointer
  ) {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "what it calls registers the thread".} =
    ## As a Runtime in C: the kit's callback is the outermost of the library on this thread.
    let o = cast[ptr OnC](arg)
    for c in o.calls:
      c.failOnC(ecTransport, OutOfReach)

  suite "route lease on a thread that C made (DECISIONS G339, G1458)":
    test "a callback of the module's that uses a lease keeps what its frame holds":
      var r = remote(confined = false)
      r.open()
      var o = OnC(s: r.s)
      check onFreshThread(usesLease, addr o)
      check o.intact == 10
      r.done()
      check failures.load == 0

    test "a failed call leaves nothing there":
      var r = remote(confined = false)
      r.open()
      r.far.manual.store(true)
      var o = OnC(s: r.s)
      var calls: seq[PreparedCall]
      for i in 0 ..< Calls:
        calls.add r.s.lease
          .prepareInvoke(MeterReadRequest(channel: 1), hearsFailure, addr o)
          .expect("a call")
        calls[^1].submit()
        o.calls[i] = addr r.far.calls[r.far.prepared.load - 1]
      check onFreshThread(failsCalls, addr o)
      check o.intact == Calls
      when not defined(useMalloc):
        # The second half of them needed no more memory than the first.
        check o.after - o.before < Calls div 2 * OutOfReach.len
      for c in calls:
        check c.release().isOk
      r.far.manual.store(false)
      r.done()

suite "route lease of a plain module: who waits for a handler (ROUTE-LEASE R11, R12)":
  test "that has ended its own subscription, on a thread of the lease's":
    # The set's close and the release of its binding, whose owner then frees what the
    # handler uses. The instance joins that thread only when it stops.
    for release in [false, true]:
      for inEnd in [false, true]:
        for leaseFirst in [false, true]:
          var r = remote(false)
          let rc = if release: r.far else: r.near
          let s = r.s
          if not release:
            check s.set.close().isOk
            s.set = newRouteSet(r.services).expect("a set")
          discard leaseOn(s.set, rc, s, twoClocks = true)
          {.cast(gcsafe).}:
            ownSub = s.lease.listen(s)
          s.got.store(ord(inEnd))
          if inEnd:
            s.inSubEnd = leavesFirst
          else:
            s.inEvent = leavesFirst
          rc.hookUser = s
          rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
            # Both come while the subscription moves, so the lease's own thread has them.
            if what != "unsubscribe" or rc.handles[0].unsubscribes.load != 1 or
                rc.handles[1].unsubscribes.load != 0:
              return
            if cast[S](rc.hookUser).got.load == 1:
              rc.handles[0].addr.endSubscriptions(ecNotAuthorised)
            else:
              rc.handles[0].addr.deliver(1)
          let h = s.lease.handle().expect("a handle")
          check s.lease.handleInstead(h).isOk
          check soon(s.invalid.load == 1)
          rc.hook = nil
          if leaseFirst:
            check s.lease.close().isOk
          var after: Atomic[int]
          var t: Thread[Closes]
          createThread(t, ends, Closes(s: s, release: release, after: addr after))
          check not eventually(
            proc(): bool =
              {.cast(gcsafe).}:
                after.load != 0,
            60,
          )
          s.gate.store(true)
          joinThread(t)
          check after.load == 1
          s.gate.store(false)
          if release:
            check s.set.close().isOk
          r.done()

# A module that stops without closing the set ------------------------------------------------

proc ownDestroy(s: S) {.nimcall, gcsafe, raises: [].} =
  s.note("the module's destroy")

proc awaitGone(s: S) {.nimcall, gcsafe, raises: [].} =
  ## Until the kit has seen the module's own destroy return.
  discard eventually(
    proc(): bool =
      {.cast(gcsafe).}:
        moduleGone(plainServices.remoteRegistry)
  )

proc moveThenAwaitGone(s: S) {.nimcall, gcsafe, raises: [].} =
  ## In a handler: a thread of the lease's has the hook to call once this has returned.
  must s.lease.handleInstead(s.lease.handle().get(nil)).isOk
  s.got.store(77)
  s.awaitGone()

proc takeHandle(s: S) {.thread.} =
  must s.lease.handle().isErr

proc publishOne(rc: ptr MockRc) {.thread.} =
  rc.publish(1)

var
  failing: Thread[ptr MockRc]
  asking: Thread[S]
  heldClock: OwnedClock

proc holdHandle(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
  ## The new handle is made only when the module is gone, and its clock with it.
  if what == "materialize":
    {.cast(gcsafe).}:
      heldClock.reading.store(true)
      must soon(heldClock.freed.load)

proc ownSet(r: var Remote) =
  ## A lease over the module's own binding, with a handle, in a set that nobody closes.
  check r.s.set.close().isOk
  r.s.gate.store(false)
  r.near.hookUser = r.s
  discard
    leaseOn(newRouteSet(r.services).expect("a set"), r.near, r.s, twoClocks = true)
  check r.use() == 0

proc holdRenewal(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
  if what == "renew_route":
    let s = cast[S](rc.hookUser)
    s.got.store(77)
    s.awaitGate()

var
  useOver, stopping, onHelper, mayRelease, stopped: Atomic[bool]
  dropping, running, waits, ran: Atomic[bool] ## what a pause of the finals has seen
  ofPause: tuple[services: ModuleServices, near: ptr MockRc, s: S]

proc renewsNow(s: S) {.thread.} =
  must s.lease.renewNow().error.code == ecNotReady
  useOver.store(true)

proc holdReleases(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
  ## The first is the stop's, which is between two leases until a callback has closed the
  ## second one. The next is that lease's own, on its thread.
  if what != "route release":
    return
  if not stopping.exchange(true):
    must soon(cast[S](rc.hookUser).got.load == 77)
  elif not onHelper.exchange(true):
    must soon(mayRelease.load)

proc stops(ctx: ptr LogosModuleContext) {.thread.} =
  {.cast(gcsafe).}:
    kitDestroy(ctx, disposePlain)
  stopped.store(true)

proc useBesideClosedSet(r: var Remote, t: var Thread[S]) =
  ## A confined module has closed its set, and a use of a lease on a thread that is not the
  ## module's is still at the Runtime. Nobody else holds that lease.
  for flag in [
    addr useOver, addr dropping, addr running, addr waits, addr mayRelease, addr stopped
  ]:
    flag[].store(false)
  r.near.hookUser = r.s
  {.cast(gcsafe).}:
    ofPause = (r.services, r.near, r.s)
  r.inst.run(
    proc(s: S) {.nimcall, gcsafe, raises: [].} =
      must s.set.close().isOk
      {.cast(gcsafe).}:
        let set = newRouteSet(ofPause.services).expect("a set")
        discard leaseOn(set, ofPause.near, s, twoClocks = true)
  )
  check r.use() == 0
  r.s.gate.store(false)
  r.near.hook = holdRenewal
  createThread(t, renewsNow, r.s)
  let near = r.near
  let s = r.s
  check soon(s.got.load == 77)
  r.inst.run(
    proc(s: S) {.nimcall, gcsafe, raises: [].} =
      must s.set.close().isOk
  )
  check soon(near.closes.load == 1)
  for _ in 0 ..< 3:
    r.inst.settle() # the answer of `close_route`

var
  frees: Atomic[int] ## how often the last reference of a lease went
  carried: LeaseSubscription

proc movesOnce(s: S) {.thread.} =
  kitEnter()
  must s.lease.handleInstead(s.lease.handle().get(nil)).isOk

proc endTheUse(what: cstring) {.nimcall, gcsafe, raises: [].} =
  ## The use ends when the stop has found its lease.
  if what == "run" and not running.exchange(true):
    {.cast(gcsafe).}:
      ofPause.s.gate.store(true)
    must soon(useOver.load)

proc holdTheDrop(what: cstring) {.nimcall, gcsafe, raises: [].} =
  ## A thread that takes its lease out of the list has not done it yet.
  if what == "run":
    running.store(true)
  elif what == "wait":
    waits.store(true)
  elif what == "ran":
    ran.store(true)
  elif what == "drop" and not dropping.exchange(true):
    must soon(mayRelease.load)

proc stopsInstance(inst: ptr Instance) {.thread.} =
  inst[].destroy()
  stopped.store(true)

proc closesSet(s: S) {.thread.} =
  must s.set.close().isOk

suite "route leases whose module is gone (ROUTE-LEASE R11, R12)":
  test "a use may end while the stop ends its lease, whose set is closed":
    var r = remote(confined = true)
    var t: Thread[S]
    r.useBesideClosedSet(t)
    finalsPause = endTheUse
    r.done()
    joinThread(t)
    finalsPause = nil
    check running.load and useOver.load and failures.load == 0
    check r.near.closes.load == 1 and r.near.handles[0].releases.load == 1

  test "and the stop waits for a use that is freeing it":
    var r = remote(confined = true)
    var t: Thread[S]
    r.useBesideClosedSet(t)
    finalsPause = holdTheDrop
    r.s.gate.store(true)
    check soon(dropping.load)
    var stop: Thread[ptr Instance]
    createThread(stop, stopsInstance, addr r.inst)
    check soon(waits.load) and not running.load and not stopped.load
    mayRelease.store(true)
    joinThread(t)
    joinThread(stop)
    finalsPause = nil
    check not running.load
    r.done()
    check useOver.load and failures.load == 0
    check r.near.closes.load == 1 and r.near.handles[0].releases.load == 1

  test "the stop waits for a set's close beside it that takes its lease out":
    var r = remote(confined = false)
    r.ownSet()
    for flag in [addr dropping, addr running, addr ran, addr mayRelease, addr stopped]:
      flag[].store(false)
    finalsPause = holdTheDrop
    var t: Thread[S]
    var stop: Thread[ptr LogosModuleContext]
    createThread(t, closesSet, r.s)
    check soon(dropping.load)
    createThread(stop, stops, r.ctx)
    check soon(running.load)
    check not eventually(
      proc(): bool =
        ran.load or stopped.load,
      400, # a Runtime call of the stop takes 80 under a sanitizer
    )
    mayRelease.store(true)
    joinThread(t)
    joinThread(stop)
    finalsPause = nil
    check r.near.closes.load == 1 and r.near.handles[0].releases.load == 1
    check failures.load == 0

  test "a set's close that the stop overtakes still has its lease":
    # The stop has the lease before the close takes it out of the list, and has ended it
    # before the close gives it up.
    var r = remote(confined = false)
    r.ownSet()
    for flag in [addr dropping, addr running, addr ran, addr stopped]:
      flag[].store(false)
    frees.store(0)
    finalsPause = proc(what: cstring) {.nimcall, gcsafe, raises: [].} =
      if what == "run":
        running.store(true)
        must soon(dropping.load)
      elif what == "drop" and not dropping.exchange(true):
        must soon(running.load)
      elif what == "ran":
        ran.store(true)
      elif what == "forget":
        must soon(ran.load) and frees.load == 0
      elif what == "last":
        frees += 1
    var t: Thread[S]
    var stop: Thread[ptr LogosModuleContext]
    createThread(stop, stops, r.ctx)
    check soon(running.load)
    createThread(t, closesSet, r.s)
    joinThread(t)
    joinThread(stop)
    finalsPause = nil
    check ran.load and frees.load == 1 and failures.load == 0
    check r.near.closes.load == 1 and r.near.handles[0].releases.load == 1

  test "a subscription that was refused, but not ended at the binding, is not known":
    # The admission ends while it is made. Its memory stays, since the binding still has
    # it, and the lease's does not.
    var r = remote(confined = false)
    discard leaseOn(r.s.set, r.far, r.s, twoClocks = true)
    check r.use() == 0
    r.far.handles[0].unsubscribeCode.store(int32(ord(ecModule)))
    r.far.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      if what == "subscribe":
        rc.handles[0].addr.deliver(1, valid = false)
        rc.endAdmission()
        must cast[S](rc.hookUser).lease.handle().isErr
    let made = r.s.lease.subscribe(
      MeterChangedEvent,
      seenEvent,
      onInvalid = proc(
          sub: LeaseSubscription, reason: string, user: pointer
      ) {.nimcall, gcsafe, raises: [].} =
        {.cast(gcsafe).}:
          carried = sub,
      user = r.s,
    )
    check made.isErr and made.error.code == ecNotAuthorised
    check r.far.handles[0].unsubscribes.load == 1
    frees.store(0)
    finalsPause = proc(what: cstring) {.nimcall, gcsafe, raises: [].} =
      if what == "last":
        frees += 1
    check r.s.set.close().isOk
    check soon(frees.load == 1)
    let a = carried.unsubscribe()
    check a.isErr and a.error.code == ecInvalidParams
    finalsPause = nil
    r.s.set = newRouteSet(r.binding).expect("a set") # for `done`
    r.done()

  test "a use that is under way at the stop ends the lease's memory by itself":
    # A sanitizer sees whether it still asks the instance's registry.
    var r = remote(confined = false)
    r.ownSet()
    r.near.hook = holdRenewal
    var t: Thread[S]
    createThread(t, renewsNow, r.s)
    check soon(r.s.got.load == 77)
    r.done()
    r.s.gate.store(true)
    joinThread(t)
    check r.near.closes.load == 1 and r.near.handles[0].releases.load == 1
    check r.s.lease.isDone and failures.load == 0

  test "the stop waits for a thread that a use beside it has started":
    var r = remote(confined = false)
    r.ownSet()
    for flag in [addr stopping, addr onHelper, addr mayRelease, addr stopped]:
      flag[].store(false)
    r.s.inSubEnd = proc(s: S) {.nimcall, gcsafe, raises: [].} =
      s.invalid += 1
      must soon(stopping.load)
      # Its handle may not be released in here, so a thread of the lease's does it.
      must s.lease.close().isOk
      s.got.store(77)
      s.awaitGate()
    discard r.s.lease.listen(r.s)
    # The one made last is ended first.
    let other = newLease(
        r.s.set, rcSchema().root, Schema, clock = clockOf(r.near, true)
      )
      .expect("a lease")
    check other.handle().isOk
    r.near.hook = holdReleases
    var t: Thread[ptr MockHandle]
    var stop: Thread[ptr LogosModuleContext]
    createThread(t, endOwn, addr r.near.handles[0])
    check soon(r.s.invalid.load == 1)
    createThread(stop, stops, r.ctx)
    check soon(onHelper.load)
    r.s.gate.store(true)
    joinThread(t)
    check not eventually(
      proc(): bool =
        stopped.load,
      60,
    )
    mayRelease.store(true)
    joinThread(stop)
    check r.near.closes.load == 2 and r.near.late.load == 0 and failures.load == 0
    for k in 0 ..< 2:
      check r.near.handles[k].releases.load == 1

  test "a handler on a thread of the lease's outlives neither the lease nor the stop":
    # A use's move leaves an event to that thread, which starts when the stop has joined
    # the others. The handler gives its subscription up, which needs the lease once more.
    var r = remote(confined = false)
    r.ownSet()
    for flag in [addr dropping, addr running, addr ran, addr stopped]:
      flag[].store(false)
    frees.store(0)
    r.s.inEvent = proc(s: S) {.nimcall, gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        must carried.unsubscribe().isOk
      s.got.store(77)
      s.awaitGate()
    carried = r.s.lease.listen(r.s)
    r.near.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      if what == "unsubscribe" and not dropping.exchange(true):
        rc.handles[0].addr.deliver(5)
        must soon(running.load)
    finalsPause = proc(what: cstring) {.nimcall, gcsafe, raises: [].} =
      if what == "last":
        frees += 1
      elif what == "run" and not running.exchange(true):
        {.cast(gcsafe).}:
          must soon(ofPause.s.got.load == 77)
      elif what == "ran":
        ran.store(true)
    ofPause = (r.services, r.near, r.s)
    var t: Thread[S]
    var stop: Thread[ptr LogosModuleContext]
    createThread(t, movesOnce, r.s)
    check soon(dropping.load)
    createThread(stop, stops, r.ctx)
    joinThread(t)
    check soon(ran.load) and frees.load == 0
    check not eventually(
      proc(): bool =
        stopped.load,
      60,
    )
    r.s.gate.store(true)
    joinThread(stop)
    # Its set still has it, and nothing else does.
    check frees.load == 0 and r.s.lease.isDone
    check r.s.set.close().isOk
    finalsPause = nil
    check frees.load == 1 and failures.load == 0
    for k in 0 ..< 2:
      check r.near.handles[k].releases.load == 1

  test "no end begins after a plain module's own destroy":
    var r = remote(confined = false)
    r.open()
    discard r.s.lease.listen(r.s)
    r.s.inEvent = proc(s: S) {.nimcall, gcsafe, raises: [].} =
      if s.count == 1:
        s.rc.endAdmission()
        discard s.lease.handle() # so that a thread of the lease's tells the end
    r.s.inSubEnd = awaitGone
    r.far.publish(1)
    check soon(r.s.told.len == 1)
    r.done(ownDestroy)
    check r.s.told ==
      @["subscription " & Denied, "the module's destroy", "close_route", "release"]
    check r.s.ended.load == 0

  test "no replacement hook, over a remote binding and over the module's own":
    for own in [false, true]:
      var r = remote(confined = false)
      let rc = (if own: r.near else: r.far)
      if own:
        check r.s.set.close().isOk
        r.s.set = newRouteSet(r.services).expect("a set")
      r.s.gate.store(false)
      discard leaseOn(r.s.set, rc, r.s, twoClocks = true)
      check r.use() == 0
      r.s.inEvent = moveThenAwaitGone
      discard r.s.lease.listen(r.s)
      var t: Thread[ptr MockRc]
      createThread(t, publishOne, rc)
      check soon(r.s.got.load == 77)
      r.done(ownDestroy)
      joinThread(t)
      check rc.made.load == 2 and rc.closes.load == 1
      check r.s.replaced.load == 0
      check r.s.told[0] == "the module's destroy"

  test "nor when the module's creation fails":
    proc createFails(
        init: ModuleInit
    ): Result[pointer, InvocationFailure] {.nimcall, gcsafe.} =
      {.cast(gcsafe).}:
        plainServices = init.services
        let s = plainOwn.seen
        let set = newRouteSet(init.services).expect("a set")
        discard leaseOn(set, s.rc, s, twoClocks = true).listen(s)
        try:
          createThread(failing, publishOne, s.rc)
        except ResourceExhaustedError:
          must(false)
        must soon(s.got.load == 77)
      err(failure(ecModule, "no module"))

    failures.store(0)
    let rc = newMock()
    let s = newSeen(rc)
    s.inEvent = moveThenAwaitGone
    plainOwn = (nil, s)
    var inp = kitruntime.input()
    inp.runtimeControl = addr rc.binding
    var ctx: ptr LogosModuleContext
    check int(kitInit(addr inp, addr ctx, false, createFails).code) != 0
    joinThread(failing)
    check ctx == nil and s.replaced.load == 0 and failures.load == 0
    check rc.made.load == 2 and rc.closes.load == 1

  test "a confined module's is not told what was queued behind its destroy":
    var r = remote(confined = true)
    r.open()
    r.far.endAdmission()
    r.done(
      proc(s: S) {.nimcall, gcsafe, raises: [].} =
        # A thread of the module's finds the end. The callbacks are for this one.
        {.cast(gcsafe).}:
          try:
            createThread(asking, takeHandle, s)
          except ResourceExhaustedError:
            must(false)
          joinThread(asking)
        must s.lease.isDone
        s.ownDestroy()
    )
    check r.s.told == @["the module's destroy", "close_route", "release"]

  test "a clock that was given is read no more":
    failures.store(0)
    let rc = newMock()
    var inst = newInstance(rc)
    heldClock.rc = rc
    heldClock.freed.store(false)
    heldClock.reading.store(false)
    let set = newRouteSet(inst.services).expect("a set")
    inst.seen.lease = newLease(
        set, rcSchema().root, Schema, clock = clockOf(addr heldClock)
      )
      .expect("a lease")
    rc.hook = holdHandle
    inst.run(
      proc(s: S) {.nimcall, gcsafe, raises: [].} =
        must s.lease.renewIfDue().isOk
        must s.lease.handle().error.code == ecNotReady
    )
    check soon(heldClock.reading.load)
    inst.destroy(
      after = proc(s: S) {.nimcall, gcsafe, raises: [].} =
        {.cast(gcsafe).}:
          heldClock.freed.store(true)
          # Time for a reading, while this holds up the rest of the stop.
          discard eventually(
            proc(): bool =
              {.cast(gcsafe).}:
                heldClock.late.load > 0,
            200,
          )
    )
    check heldClock.freed.load and heldClock.late.load == 0 and failures.load == 0
    check rc.made.load == 1 and rc.closes.load == 1

suite "route leases over a remote binding: threads":
  test "a lease that a release has ended tries no refused resubscription [G1417]":
    # It holds its handle still, for a renewal that runs, and the pause is over.
    var r = remote(false)
    r.open()
    r.far.handles[0].addr.endHandle(ecNotReady)
    r.far.subscribeCode.store(ord(ecNotReady))
    check r.use() == 0
    let asked = r.far.subscribes.load
    r.s.gate.store(false)
    r.s.got.store(0)
    r.far.hook = holdRenewal
    var t: Thread[S]
    createThread(t, renewsNow, r.s)
    let s = r.s
    check soon(s.got.load == 77)
    var rel: Thread[RemoteBinding]
    proc releaser(b: RemoteBinding) {.thread.} =
      kitEnter()
      must release(b).isOk

    createThread(rel, releaser, r.binding)
    check soon(s.lease.renewIfDue().isErr) # the release has ended it
    check r.far.handles[1].releases.load == 0
    check r.far.subscribes.load == asked
    r.far.advance(1_000)
    check r.s.lease.renewIfDue().error.code == ecNotReady
    check r.far.subscribes.load == asked
    r.far.hook = noteFar
    r.s.gate.store(true)
    joinThread(t)
    joinThread(rel)
    r.done()

  test "nor does one that the release has not come to yet":
    # It refuses every use from its beginning, and waits here for a renewal in the set
    # made last, which it empties first.
    var r = remote(false)
    r.open()
    r.far.handles[0].addr.endHandle(ecNotReady)
    r.far.subscribeCode.store(ord(ecNotReady))
    check r.use() == 0
    let asked = r.far.subscribes.load
    let other = newSeen(r.far)
    discard
      leaseOn(newRouteSet(r.binding).expect("a set"), r.far, other, twoClocks = true)
    check other.lease.renewIfDue().isOk
    r.s.gate.store(false)
    r.s.got.store(0)
    r.far.hook = holdRenewal
    var t: Thread[S]
    createThread(t, renewsNow, other)
    let s = r.s
    check soon(s.got.load == 77)
    var rel: Thread[RemoteBinding]
    proc releaser(b: RemoteBinding) {.thread.} =
      kitEnter()
      must release(b).isOk

    createThread(rel, releaser, r.binding)
    check soon(s.lease.renewIfDue().isErr)
    r.far.advance(1_000)
    check s.lease.renewIfDue().error.code == ecNotReady
    check not s.lease.isDone and r.far.subscribes.load == asked
    r.far.hook = noteFar
    r.s.gate.store(true)
    joinThread(t)
    joinThread(rel)
    check s.lease.isDone and r.far.subscribes.load == asked
    check other.set.close().isOk
    r.done()

  test "a lease for each thread over one set, one of them foreign, until the release":
    for round in 0 ..< 5:
      var r = remote(false, admission = false)
      var stop: Atomic[bool]
      var bad, served, over: Atomic[int]
      var ws: array[5, Worker]
      var ts: array[5, Thread[ptr Worker]]
      for i in 0 ..< ws.len:
        let seen = newSeen(r.far)
        ws[i] = Worker(
          r: addr r,
          seen: seen,
          lease: leaseOn(r.s.set, r.far, seen),
          stop: addr stop,
          bad: addr bad,
          served: addr served,
          over: addr over,
        )
        discard ws[i].lease.listen(seen)
      for i in 0 ..< ts.len:
        createThread(ts[i], (if i == 4: lastWorker else: nimWorker), addr ws[i])
      for _ in 0 ..< 10:
        sleep(2)
        r.far.advance(Validity - 1_000)
        r.far.publish(1)
      check soon(served.load > 0) # the threads may not have run yet
      check release(r.binding).isOk
      for t in ts.mitems:
        joinThread(t)
      check bad.load == 0
      check over.load == 5
      for w in ws:
        check w.seen.ended.load == 1 and w.seen.subEnded.load == 1
        check w.seen.told == @["subscription " & Gone, "lease " & Gone]
      check r.far.closes.load == 5
      check r.s.set.close().isOk
      r.done()
