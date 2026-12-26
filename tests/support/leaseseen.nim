## Test support for the route lease: what a lease's callbacks saw, in shared memory, and
## what a test has them do. For `test_kit_lease*`, over `leasemock`.

{.push raises: [], gcsafe.}

import std/[atomics, importutils, locks, os]
import logos_sdk/kit/lease
import logos_sdk/codegen/kitrt
import logos_sdk/testing/generated/meter_module_calls
import ./leasemock

export lease, leasemock, meter_module_calls

type Seen* = object
  lock: Lock
  values: array[4096, uint64] ## the events, in order
  n: Atomic[int]
  replaced*, reopened*, ended*, subEnded*, invalid*: Atomic[int]
  endCode*, subEndCode*: Atomic[int]
  oldIndex*, newIndex*: Atomic[int] ## of the last replacement
  movedFirst*: Atomic[int] ## hooks that found the lease's subscriptions moved
  inside: Atomic[int] ## handlers running now
  overlaps*: Atomic[int] ## handlers that ran beside another
  lease*: RouteLease
  set*: RouteSet
  rc*: ptr MockRc
  inEvent*, inReplaced*, inEnd*, inSubEnd*:
    proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} ## what the callback does
  got*: Atomic[int] ## for what a callback found out
  gate*: Atomic[bool]
  notes: array[64, array[32, char]] ## what happened, in order
  noted: int

proc newSeen*(rc: ptr MockRc): ptr Seen =
  result = keep(Seen)
  initLock(result.lock)
  result.rc = rc
  result.endCode.store(-1)
  result.subEndCode.store(-1)

proc awaitGate*(s: ptr Seen) =
  ## Waits for `gate`, longer than any `eventually` of a test: else a check that should
  ## fail with this callback still running passes once it gives up.
  for _ in 0 ..< 4:
    if eventually(
      proc(): bool =
        s.gate.load
    ):
      return

proc note*(s: ptr Seen, what: string) =
  acquire(s.lock)
  for i in 0 ..< min(what.len, 31):
    s.notes[s.noted][i] = what[i]
  inc s.noted
  release(s.lock)

proc told*(s: ptr Seen): seq[string] =
  acquire(s.lock)
  for i in 0 ..< s.noted:
    var one = ""
    for ch in s.notes[i]:
      if ch == '\0':
        break
      one.add ch
    result.add one
  release(s.lock)

proc events*(s: ptr Seen): seq[uint64] =
  acquire(s.lock)
  for i in 0 ..< s.n.load:
    result.add s.values[i]
  release(s.lock)

proc count*(s: ptr Seen): int =
  s.n.load

proc isIdle*(l: RouteLease): bool =
  ## Nothing that a use has begun still runs, or is still to be told or tried. A test waits
  ## for it before it moves the clock: the new end is set at the end of a renewal, and the
  ## next pause at the end of a try [G1417].
  privateAccess(typeof(l[]))
  acquire(l.lock)
  result = not l.renewing and l.tellFirst == nil and not l.telling
  release(l.lock)

proc mock(h: RouteHandle): ptr MockHandle =
  cast[ptr MockHandle](h.raw.state)

proc indexOf*(h: RouteHandle): int =
  ## The mock's number of a lease's handle.
  h.mock.index

proc seenEvent*(ev: MeterChangedEvent, user: pointer) {.nimcall, gcsafe, raises: [].} =
  let s = cast[ptr Seen](user)
  if s.inside.fetchAdd(1) > 0:
    s.overlaps += 1
  acquire(s.lock)
  s.values[s.n.load] = ev.value
  s.n += 1
  release(s.lock)
  if s.inEvent != nil:
    s.inEvent(s)
  s.inside -= 1

proc seenReplaced*(
    old, new: RouteHandle, reopened: bool, user: pointer
) {.nimcall, gcsafe, raises: [].} =
  let s = cast[ptr Seen](user)
  if reopened:
    s.reopened += 1
  s.oldIndex.store(old.indexOf)
  s.newIndex.store(new.indexOf)
  if new.mock.subscriptions > 0: # not by `s.rc`: the lease may be over another binding
    s.movedFirst += 1
  if s.inReplaced != nil:
    s.inReplaced(s)
  s.replaced += 1

proc seenEnd*(code: ErrorCode, user: pointer) {.nimcall, gcsafe, raises: [].} =
  let s = cast[ptr Seen](user)
  s.endCode.store(ord(code))
  s.note("lease " & $code)
  if s.inEnd != nil:
    s.inEnd(s)
  s.ended += 1

proc seenSubEnd*(
    sub: LeaseSubscription, reason: ErrorCode, user: pointer
) {.nimcall, gcsafe, raises: [].} =
  let s = cast[ptr Seen](user)
  s.subEndCode.store(ord(reason))
  s.note("subscription " & $reason)
  if s.inSubEnd != nil:
    s.inSubEnd(s)
  s.subEnded += 1

proc seenInvalid*(
    sub: LeaseSubscription, reason: string, user: pointer
) {.nimcall, gcsafe, raises: [].} =
  cast[ptr Seen](user).invalid += 1

proc clockOf*(rc: ptr MockRc, both = false): LeaseClock =
  ## The mock's: its wall clock for both, or two.
  LeaseClock(wallMs: mockClock, monoMs: (if both: mockMono else: nil), user: rc)

type OwnedClock* = object ## A clock that its owner may free after the set's close.
  rc*: ptr MockRc
  freed*: Atomic[bool] ## it has: a reading now is a fault
  late*: Atomic[int] ## such readings
  holds*, reading*: Atomic[bool] ## while `holds`, a reading waits, and says so

proc ownedClock(user: pointer): uint64 {.nimcall, gcsafe, raises: [].} =
  let c = cast[ptr OwnedClock](user)
  if c.freed.load:
    c.late += 1
  while c.holds.load:
    c.reading.store(true)
    sleep(1)
  c.rc.wall.load

proc clockOf*(c: ptr OwnedClock): LeaseClock =
  LeaseClock(wallMs: ownedClock, user: c)

proc leaseOn*(
    set: RouteSet, rc: ptr MockRc, seen: ptr Seen, key = "", twoClocks = false
): RouteLease =
  result = newLease(
      set,
      rcSchema().root,
      Schema,
      requestKey = key,
      onReplaced = seenReplaced,
      onEnd = seenEnd,
      user = seen,
      clock = clockOf(rc, twoClocks),
    )
    .expect("a lease")
  seen.lease = result
  seen.set = set

proc quietLease*(set: RouteSet, rc: ptr MockRc) =
  ## One that says nothing. It goes with its set.
  discard
    newLease(set, rcSchema().root, Schema, clock = clockOf(rc, false)).expect("a lease")

proc listen*(lease: RouteLease, seen: ptr Seen): LeaseSubscription =
  lease.subscribe(MeterChangedEvent, seenEvent, seenSubEnd, seenInvalid, seen).expect(
    "a subscription"
  )

{.pop.}
