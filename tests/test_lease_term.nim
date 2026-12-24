## The route lease's decisions (`logos_sdk/kit/leaseterm`), without any I/O
## (logos-sdk-common docs/ROUTE-LEASE.md R2, R3, R7, R11).

import unittest2
import results
import logos_sdk_common/contracts/rc_types
import logos_sdk_common/iface/outcome
import logos_sdk/kit/leaseterm

const
  Wall = 1_800_000_000_000'u64
  Mono = 1000'u64
  Max = high(uint64)

func at(ms: uint64): LeaseTime =
  LeaseTime(wall: Wall + ms, mono: Mono + ms)

func termOf(ms: uint64): LeaseTerm =
  discard result.take(true, atWall(Wall + ms, at(0)), at(0), fresh = true)

suite "route lease: what is left (ROUTE-LEASE R2, R3) [G1401, G1402]":
  test "the smaller of two clocks":
    let l = atWall(Wall + 60_000, at(0))
    check l.left(at(10_000)) == 50_000
    # The wall clock was set back an hour, or the monotonic one slept.
    check l.left(LeaseTime(wall: Wall - 3_600_000, mono: Mono + 10_000)) == 50_000
    check l.left(LeaseTime(wall: Wall + 59_000, mono: Mono + 10_000)) == 1_000
    check l.left(at(61_000)) == -1_000
    # An end in the past, and one before the monotonic clock's start.
    check atWall(Wall - 500, at(0)).left(at(0)) == -500
    check atWall(Wall - 5_000, at(0)).left(at(0)) == -5_000
    # Nothing wraps.
    check at(5).after(Max).wall == Max
    check at(5).after(Max).left(at(5)) == NoLeaseEnd
    check atWall(Max, at(0)).left(at(0)) == NoLeaseEnd
    check atWall(0, LeaseTime(wall: Max, mono: 0)).left(LeaseTime(wall: Max, mono: 0)) ==
      -NoLeaseEnd

  test "due at a tenth of the validity, or five seconds":
    let t = termOf(600_000)
    check not t.due(at(540_000), 0)
    check t.due(at(540_001), 0)
    let s = termOf(20_000)
    check not s.due(at(15_000), 0)
    check s.due(at(15_001), 0)
    # For a deadline longer than what is left.
    check not s.due(at(0), 20_000)
    check s.due(at(0), 20_001)
    check s.due(at(0), Max)
    check s.fits(at(0), 20_000)
    check not s.fits(at(0), 20_001)
    check not s.fits(at(0), Max)
    check not s.fits(at(20_000), 0)
    # A validity of nothing at all is always due; no end never is.
    var z: LeaseTerm
    discard z.take(true, atWall(Wall, at(0)), at(0), fresh = true)
    check z.due(at(0), 0)
    var none: LeaseTerm
    check none.take(false, LeaseLimit(), at(0), fresh = true)
    check not none.due(at(1_000_000), Max)
    check none.fits(at(1_000_000), Max)
    check none.left(at(1_000_000)) == NoLeaseEnd

  test "what moves the end, and what that gains [G1400]":
    var t = termOf(60_000)
    check t.validity == 60_000
    # Later: a gain.
    check t.take(true, atWall(Wall + 110_000, at(50_000)), at(50_000), fresh = false)
    check t.validity == 60_000
    check t.left(at(50_000)) == 60_000
    # The same again gains nothing, and the validity stays that of when it was
    # learned.
    check not t.take(
      true, atWall(Wall + 110_000, at(105_000)), at(105_000), fresh = false
    )
    check t.validity == 60_000
    # Also with a wall clock set back meanwhile: the monotonic end does not move out
    # with it.
    let back = LeaseTime(wall: Wall, mono: Mono + 105_000)
    check not t.take(true, atWall(Wall + 110_000, back), back, fresh = false)
    check t.left(back) == 5_000
    # Sooner: taken over, and no gain.
    check not t.take(
      true, atWall(Wall + 108_000, at(105_000)), at(105_000), fresh = false
    )
    check t.left(at(105_000)) == 3_000
    # Away: a gain. And back.
    check t.take(false, LeaseLimit(), at(105_000), fresh = false)
    check not t.take(false, LeaseLimit(), at(105_000), fresh = false)
    check not t.take(
      true, atWall(Wall + 200_000, at(105_000)), at(105_000), fresh = false
    )
    check t.left(at(105_000)) == 95_000
    # A fresh handle's counts anew, the same moment or not.
    discard t.take(true, atWall(Wall + 200_000, at(190_000)), at(190_000), fresh = true)
    check t.validity == 10_000

  test "capped by an admission (R11) [G1403]":
    var t = LeaseTerm(capped: true, cap: atWall(Wall + 100_000, at(0)))
    check t.take(true, atWall(Wall + 60_000, at(0)), at(0), fresh = true)
    check not t.atCap
    check t.due(at(56_000), 0)
    check t.take(true, atWall(Wall + 116_000, at(56_000)), at(56_000), fresh = false)
    check t.left(at(56_000)) == 44_000
    # At the cap nothing is due any more, whatever the deadline: no renewal can gain.
    check t.atCap
    check not t.due(at(99_000), 0)
    check not t.due(at(99_000), 60_000)
    check t.next(at(99_000), 0) == lsHandle
    check t.next(at(99_000), 60_000) == lsShort
    check not t.over(at(99_999))
    check t.over(at(100_000))
    # On either clock.
    check t.over(LeaseTime(wall: Wall + 100_000, mono: Mono))
    check t.over(LeaseTime(wall: Wall, mono: Mono + 100_000))
    # A route without an end ends with the admission.
    var u = LeaseTerm(capped: true, cap: atWall(Wall + 100_000, at(0)))
    check u.take(false, LeaseLimit(), at(0), fresh = true)
    check u.left(at(0)) == 100_000
    check u.atCap

  test "a pause after a renewal without a gain [G1402]":
    var t = termOf(60_000)
    check t.next(at(56_000), 0) == lsRenew
    t.pause(at(56_000), failed = true) # 4 s left: a second
    check t.next(at(56_999), 0) == lsHandle
    # It may help a use whose deadline does not fit.
    check t.next(at(56_999), 3_500) == lsRenew
    check t.next(at(57_000), 0) == lsRenew
    t.pause(at(57_000), failed = false) # it moved nothing: another would neither
    check t.next(at(57_100), 3_500) == lsShort
    check t.next(at(57_749), 0) == lsHandle
    check t.next(at(57_750), 0) == lsRenew
    # Never shorter than 100 ms.
    t.pause(at(59_900), failed = true)
    check t.next(at(59_999), 0) == lsHandle
    # On the monotonic clock: a wall clock set forward does not end it.
    var u = termOf(60_000)
    u.pause(at(56_000), failed = true)
    check u.next(LeaseTime(wall: Wall + 59_500, mono: Mono + 56_500), 0) == lsHandle
    # None without an end, or once it has passed.
    var none: LeaseTerm
    discard none.take(false, LeaseLimit(), at(0), fresh = true)
    none.pause(at(0), failed = true)
    check not none.paused
    t.pause(at(60_000), failed = true)
    check not t.paused

# The answers of `renew_route` --------------------------------------------------------

type Answer = LogosNSRuntimeControlRenewRouteResponse

func answer(ends = Opt.none(uint64), invocation = false): Answer =
  result.route.route = "route-1"
  result.route.state =
    LogosNSRuntimeControlRouteState(kind: LogosNSRuntimeControlRouteStateKind.Ready)
  result.route.expires_at = ends
  if invocation:
    result.route.invocation =
      Opt.some(default(LogosNSRuntimeControlInvocationDescriptor))

func continued(r: Answer, revision, ends, valid: uint64): Answer =
  result = r
  result.session = Opt.some(
    LogosNSRuntimeControlRenewalSessionOutcome(
      kind: logos_NS_runtime_control_Renewal_session_continued,
      arm_logos_NS_runtime_control_Renewal_session_continued: LogosNSRuntimeControlRenewalSessionContinued(
        revision: revision, expires_at: ends, valid_for_ms: valid
      ),
    )
  )

func notContinued(r: Answer): Answer =
  result = r
  result.session = Opt.some(
    LogosNSRuntimeControlRenewalSessionOutcome(
      kind: logos_NS_runtime_control_Renewal_session_not_continued
    )
  )

func unconfirmed(r: Answer): Answer =
  result = r
  result.session = Opt.some(
    LogosNSRuntimeControlRenewalSessionOutcome(
      kind: logos_NS_runtime_control_Renewal_session_unconfirmed
    )
  )

func context(
    gone = false, afterDescriptor = false, revision = Opt.none(uint64)
): RenewalContext =
  RenewalContext(
    gone: gone,
    afterDescriptor: afterDescriptor,
    revision: revision,
    start: at(0),
    now: at(100),
  )

func isFailed(p: LeasePlan): bool =
  p.what == ldKeep and not p.moves and p.failure.isSome and
    p.failure.get.code == ecNotReady

suite "route lease: what a renewal's answer means (ROUTE-LEASE R2) [G1400]":
  test "no session: the same Runtime keeps the handle":
    let a = answer(Opt.some(Wall + 60_000))
    var p = readRenewal(a, context(false, true, Opt.some(7'u64)))
    check p.what == ldKeep
    check p.renewed
    check p.moves
    check p.failure.isNone
    check p.ends
    check p.limit == LeaseLimit(wall: Wall + 60_000, mono: Mono + 60_000)
    check p.revision.isNone
    check not p.afterDescriptor
    # Its handle gone, the same renewal makes one.
    check readRenewal(a, context(true)).what == ldMake
    check not readRenewal(answer(), context()).ends
    var over = a
    over.route.state =
      LogosNSRuntimeControlRouteState(kind: LogosNSRuntimeControlRouteStateKind.Closed)
    p = readRenewal(over, context())
    check p.isFailed
    check not p.renewed

  test "continued: the earliest bound":
    # The session's own end, the route's, and `valid_for_ms` from when the renewal
    # was asked for.
    let a = answer(Opt.some(Wall + 60_000))
    var p = readRenewal(a.continued(1, Wall + 20_000, 50_000), context())
    check p.what == ldKeep
    check p.moves
    check p.limit.wall == Wall + 20_000
    check p.revision == Opt.some(1'u64)
    p = readRenewal(
      answer(Opt.some(Wall + 10_000)).continued(1, Wall + 20_000, 50_000), context()
    )
    check p.limit.wall == Wall + 10_000
    p = readRenewal(a.continued(1, Wall + 20_000, 5_000), context())
    check p.limit == LeaseLimit(wall: Wall + 5_000, mono: Mono + 5_000)
    p = readRenewal(answer().continued(1, Wall + 20_000, Max), context())
    check p.ends
    check p.limit.wall == Wall + 20_000
    # Gone: a new handle on the continued session.
    check readRenewal(
      a.continued(3, Wall + 20_000, 50_000), context(true, false, Opt.some(2'u64))
    ).what == ldMake
    # Refused: a revision that is not newer, no validity, a bound that has passed.
    check readRenewal(
      a.continued(2, Wall + 20_000, 5_000), context(false, false, Opt.some(2'u64))
    ).isFailed
    check readRenewal(a.continued(1, Wall + 20_000, 0), context()).isFailed
    check readRenewal(a.continued(1, Wall + 100, 5_000), context()).isFailed

  test "not continued, with a descriptor: one new handle":
    let a = answer(Opt.some(Wall + 60_000), invocation = true).notContinued
    var p = readRenewal(a, context(false, false, Opt.some(4'u64)))
    check p.what == ldMake
    check p.renewed
    check not p.moves # beside a live handle
    check p.failure.isNone
    check p.afterDescriptor
    check p.revision.isNone
    p = readRenewal(a, context(true))
    check p.what == ldMake
    check p.moves
    # Again, with that handle alive: kept, and it counts as failed. With it gone:
    # another one.
    p = readRenewal(a, context(false, true))
    check p.isFailed
    check p.renewed
    check p.afterDescriptor
    check readRenewal(a, context(true, true)).what == ldMake
    # No descriptor: there is nothing to make a handle from.
    check readRenewal(answer(Opt.some(Wall + 60_000)).notContinued, context(true)).isFailed

  test "unconfirmed changes nothing":
    let a = answer(Opt.some(Wall + 60_000), invocation = true).unconfirmed
    let p = readRenewal(a, context(false, true, Opt.some(4'u64)))
    check p.isFailed
    check p.renewed
    check p.afterDescriptor
    check p.revision == Opt.some(4'u64)
    check readRenewal(a, context(true)).isFailed

  test "an open gives one ready route":
    var a = LogosNSRuntimeControlEstablishRouteResponse()
    check readOpen(a, at(0)).failure.get.code == ecModule
    a.routes.add answer(Opt.some(Wall + 60_000)).route
    let p = readOpen(a, at(0))
    check p.what == ldMake
    check p.renewed
    check p.reopened
    check p.moves
    check p.limit.wall == Wall + 60_000
    check p.route == "route-1"
    a.routes.add answer().route
    check readOpen(a, at(0)).failure.get.code == ecModule
    a.routes.setLen(1)
    a.continuations.add default(LogosNSRuntimeControlRouteContinuation)
    check readOpen(a, at(0)).failure.get.code == ecModule

  test "a retry is safe for a refused admission only (R7)":
    for code in ErrorCode:
      check retryIsSafe(code) == (code in {ecNotAuthorised, ecNotReady})
