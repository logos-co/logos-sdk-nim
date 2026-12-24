## How long a route lease's handle still lives, when a renewal is due, and what a
## renewal's answer means [IMPL] (logos-sdk-common docs/ROUTE-LEASE.md R2, R3, R11).
##
## Decisions only: no clock, no lock and no Runtime Control call of its own.
## `kit/lease` gives it the times and the answers, and carries out what it says.
## Module code does not import it.
##
## - `LeaseTime` is one reading of the wall clock and of a monotonic one, in
##   milliseconds.
## - `LeaseLimit` is one moment on both clocks. What is left to it is the smaller
##   of the two [G1401].
## - `LeaseTerm` holds the end the lease counts to, an admission's deadline that
##   caps it [G1403], and the pause after a renewal that gained nothing [G1402].
## - `readRenewal` and `readOpen` read the Runtime's answers [G1400].

{.push raises: [], gcsafe.}

import results
import logos_sdk_common/contracts/rc_types
import logos_sdk_common/iface/outcome

export results

const
  LeaseRenewFloorMs* = 5000'i64
    ## [ROUTE-LEASE R2; G348] A renewal is due with less than
    ## `max(validity div 10, this)` left.
  LeasePauseFloorMs* = 100'i64
    ## [ROUTE-LEASE R2; G1402, IMPL] The shortest pause after a renewal that
    ## gained nothing.
  NoLeaseEnd* = high(int64) ## What is left of a handle without a known end.

type
  LeaseTime* = object
    wall*: uint64 ## Unix milliseconds
    mono*: uint64 ## milliseconds since any fixed moment

  LeaseLimit* = object ## One moment, on both clocks.
    wall*, mono*: uint64

  LeaseStep* = enum ## What a use of a live handle gets.
    lsHandle ## the handle: it has the deadline left
    lsShort ## no renewal, and the handle has less than the deadline left
    lsRenew ## a renewal first

  LeaseTerm* = object ## Plain data: it lives in a lease's C memory.
    ends*: bool ## false: the handle has no known end
    limit*: LeaseLimit ## that end
    capped*: bool
    cap*: LeaseLimit
      ## an admission's deadline, which no renewal passes [SPEC RUNTIME l.2994]
    validity*: int64 ## what was left when the end was learned
    known*: bool ## an end, or that there is none, was learned
    paused*: bool
    pauseFailed*: bool
      ## the renewal before the pause failed; else it succeeded and moved nothing
    pauseUntil*: uint64 ## on the monotonic clock

  LeaseDo* = enum
    ldKeep ## the handle stays, or there is none to give
    ldMake ## a new handle on `route`
    ldOpen ## the route is over: a new one

  LeasePlan* = object ## What an answer asks of the lease.
    what*: LeaseDo
    renewed*: bool ## the Runtime said yes
    reopened*: bool ## `route` is a new route
    moves*: bool ## the lease's end moves to `limit`
    ends*: bool ## false: no known end
    limit*: LeaseLimit
    revision*: Opt[uint64] ## the session's last `continued`
    afterDescriptor*: bool
      ## the handle, once made, comes from a `not-continued` with a descriptor
    failure*: Opt[InvocationFailure] ## it counts as failed, with this
    route*: string

  RenewalContext* = object
    ## What a renewal's answer is read against: the lease's handle when the answer
    ## came.
    gone*: bool ## its end was reported, it refused the call, or there is none
    afterDescriptor*: bool ## it was made after a `not-continued` with a descriptor
    revision*: Opt[uint64]
    start*: LeaseTime ## when the renewal was asked for
    now*: LeaseTime

# Time ------------------------------------------------------------------------------

func msBetween(a, b: uint64): int64 =
  ## `b` minus `a`, at most what the type holds.
  if b >= a:
    int64(min(b - a, uint64(NoLeaseEnd)))
  else:
    -int64(min(a - b, uint64(NoLeaseEnd)))

func msAfter*(t, ms: uint64): uint64 =
  if t > high(uint64) - ms:
    high(uint64)
  else:
    t + ms

func atWall*(wall: uint64, t: LeaseTime): LeaseLimit =
  ## The moment that the wall clock names, fixed on both clocks as they show `t`
  ## now.
  if wall >= t.wall:
    return LeaseLimit(wall: wall, mono: msAfter(t.mono, wall - t.wall))
  let ago = t.wall - wall
  LeaseLimit(wall: wall, mono: (if t.mono > ago: t.mono - ago else: 0'u64))

func after*(t: LeaseTime, ms: uint64): LeaseLimit =
  ## `ms` after `t`, on both clocks.
  LeaseLimit(wall: msAfter(t.wall, ms), mono: msAfter(t.mono, ms))

func earliest*(a, b: LeaseLimit): LeaseLimit =
  LeaseLimit(wall: min(a.wall, b.wall), mono: min(a.mono, b.mono))

func left*(l: LeaseLimit, t: LeaseTime): int64 =
  ## [G1401] The smaller of what the two clocks say: a monotonic one may stand
  ## still while the machine sleeps, and a wall clock can be set back.
  min(msBetween(t.wall, l.wall), msBetween(t.mono, l.mono))

# The term --------------------------------------------------------------------------

func left*(x: LeaseTerm, t: LeaseTime): int64 =
  if x.ends:
    x.limit.left(t)
  else:
    NoLeaseEnd

func over*(x: LeaseTerm, t: LeaseTime): bool =
  ## [ROUTE-LEASE R11] The admission's deadline has passed on one of the clocks.
  x.capped and x.cap.left(t) <= 0

func atCap*(x: LeaseTerm): bool =
  ## The end has reached that deadline: no renewal can gain anything.
  x.capped and x.ends and x.limit.wall >= x.cap.wall

func covers(left: int64, needsMs: uint64): bool =
  ## A deadline of zero is none.
  needsMs == 0 or (left > 0 and uint64(left) >= needsMs)

func due*(x: LeaseTerm, t: LeaseTime, needsMs: uint64): bool =
  ## [ROUTE-LEASE R2; G348] Never without an end [SPEC RUNTIME l.3102] or at the
  ## cap; always with a validity of zero or less.
  if not x.ends or x.atCap:
    return false
  if x.validity <= 0:
    return true
  let l = x.left(t)
  l < max(x.validity div 10, LeaseRenewFloorMs) or not covers(l, needsMs)

func fits*(x: LeaseTerm, t: LeaseTime, needsMs: uint64): bool =
  ## The handle has the deadline left (none: any time). Without a known end it has
  ## any.
  if not x.ends:
    return true
  let l = x.left(t)
  l > 0 and covers(l, needsMs)

func next*(x: LeaseTerm, t: LeaseTime, needsMs: uint64): LeaseStep =
  ## [ROUTE-LEASE R2; G1402] For a use whose handle lives and has not refused its
  ## call.
  let enough = x.fits(t, needsMs)
  let without = (if enough: lsHandle else: lsShort)
  if not x.due(t, needsMs):
    return without
  # One more renewal that moves nothing gives the same handle; one after a failure
  # may give more.
  if x.paused and t.mono < x.pauseUntil and (enough or not x.pauseFailed):
    return without
  lsRenew

func take*(
    x: var LeaseTerm, ends: bool, limit: LeaseLimit, t: LeaseTime, fresh: bool
): bool =
  ## Takes the end that an answer gave, not past the cap. `fresh`: of a new handle
  ## that is not beside a live one. True when it gained something: another end, with
  ## more left than before. The same end again moves nothing, so its validity stays
  ## what it was.
  var to = limit
  var known = ends
  if x.capped:
    to = (if ends: earliest(limit, x.cap) else: x.cap)
    known = true
  let first = not x.known
  x.known = true
  let before = x.left(t)
  let same = known == x.ends and (not known or to.wall == x.limit.wall)
  if same and not fresh and not first:
    if x.ends:
      x.limit.mono = min(x.limit.mono, to.mono)
    return false
  x.ends = known
  x.limit = (if known: to else: LeaseLimit())
  x.validity = (if known: to.left(t) else: 0'i64)
  first or (not same and x.left(t) > before)

func pause*(x: var LeaseTerm, t: LeaseTime, failed: bool) =
  ## [G1402] After a renewal that failed, or moved nothing: a quarter of what is
  ## left, on the monotonic clock.
  let l = x.left(t)
  x.paused = l > 0 and l != NoLeaseEnd
  if not x.paused:
    return
  x.pauseFailed = failed
  x.pauseUntil = msAfter(t.mono, uint64(max(l div 4, LeasePauseFloorMs)))

# The answers -----------------------------------------------------------------------

func failure(code: ErrorCode, message: string): InvocationFailure =
  InvocationFailure(code: code, message: Opt.some(message))

func readRenewal*(
    resp: LogosNSRuntimeControlRenewRouteResponse, at: RenewalContext
): LeasePlan =
  ## [ROUTE-LEASE R2; G1400] The meaning of a `renew_route` that succeeded.
  template failed(why: string) =
    # `NOT_READY`: the lease has no handle to give, and sent nothing, so the
    # consumer may try again (R7).
    result.failure = Opt.some(failure(ecNotReady, why))
    return

  result.route = resp.route.route
  result.revision = at.revision
  result.afterDescriptor = at.afterDescriptor
  if resp.route.state.kind != LogosNSRuntimeControlRouteStateKind.Ready:
    failed("renew_route answered a route that is not ready")
  result.renewed = true
  if resp.route.expires_at.isSome:
    result.ends = true
    result.limit = atWall(resp.route.expires_at.unsafeGet, at.now)
  let keepOrMake = (if at.gone: ldMake else: ldKeep)
  if resp.session.isNone:
    # [SPEC RUNTIME l.3588, l.3622] The same Runtime: applied to the live handles,
    # "without replacing either".
    result.what = keepOrMake
    result.moves = true
    result.revision = Opt.none(uint64)
    result.afterDescriptor = false
    return
  case resp.session.unsafeGet.kind
  of logos_NS_runtime_control_Renewal_session_continued:
    # [SPEC RUNTIME l.3614-3616, l.3640-3643]
    let c =
      resp.session.unsafeGet.arm_logos_NS_runtime_control_Renewal_session_continued
    if at.revision.isSome and c.revision <= at.revision.unsafeGet:
      failed("a renewed session's revision is not newer")
    var limit = earliest(atWall(c.expires_at, at.now), at.start.after(c.valid_for_ms))
    if result.ends:
      limit = earliest(limit, result.limit)
    if limit.left(at.now) <= 0:
      failed("a renewed session is over already")
    result.what = keepOrMake
    result.moves = true
    result.ends = true
    result.limit = limit
    result.revision = Opt.some(c.revision)
    result.afterDescriptor = false
  of logos_NS_runtime_control_Renewal_session_not_continued:
    if resp.route.invocation.isNone:
      failed("the remote session was not continued")
    # [SPEC RUNTIME l.3602-3604] The Runtime answers this as long as an earlier
    # exchange is pending: one new handle after the first such answer, not one after
    # each.
    if not at.gone and at.afterDescriptor:
      failed("the remote session was not continued again")
    result.what = ldMake
    result.moves = at.gone
      # beside a live handle the new one may be on the old session [SPEC RUNTIME
      # l.743]
    result.revision = Opt.none(uint64)
    result.afterDescriptor = true
  of logos_NS_runtime_control_Renewal_session_unconfirmed:
    failed("the remote session's continuation is unconfirmed")

func readOpen*(
    resp: LogosNSRuntimeControlEstablishRouteResponse, now: LeaseTime
): LeasePlan =
  ## The meaning of an `establish_route` that succeeded, for one route.
  if resp.continuations.len > 0:
    # [SPEC RUNTIME l.3236] Module-facing responses have none.
    result.failure =
      Opt.some(failure(ecModule, "establish_route returned continuations"))
    return
  if resp.routes.len != 1:
    result.failure = Opt.some(
      failure(
        ecModule,
        "establish_route answered " & $resp.routes.len & " routes to a single one",
      )
    )
    return
  let rec = resp.routes[0]
  if rec.state.kind != LogosNSRuntimeControlRouteStateKind.Ready:
    result.failure =
      Opt.some(failure(ecModule, "establish_route returned a route that is not ready"))
    return
  result.what = ldMake
  result.renewed = true
  result.reopened = true
  result.moves = true
  if rec.expires_at.isSome:
    result.ends = true
    result.limit = atWall(rec.expires_at.unsafeGet, now)
  result.route = rec.route

func retryIsSafe*(code: ErrorCode): bool =
  ## [ROUTE-LEASE R7] Whether a call that failed with `code` never reached the
  ## provider, so that it may be made once more [SPEC RUNTIME l.1271-1272, l.1279;
  ## SPEC INTERFACE l.3331-3334].
  code == ecNotAuthorised or code == ecNotReady

{.pop.}
