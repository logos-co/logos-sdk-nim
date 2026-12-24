## Route leases on a confined module's thread, as chronos futures [IMPL]
## (logos-sdk-common docs/ROUTE-LEASE.md R8; DECISIONS G1404, G1409).
##
## A confined module imports this instead of `kit/lease`, which it exports. On the module
## thread, where nothing may block:
##
## - `invokeAsync(lease, request, timeoutMs)` calls a method on the lease's handle, after a
##   renewal or an open when one is due, and once more on another handle when the first
##   refused it (R7);
## - `renewNowAsync(lease)` renews on demand, `keepRenewed(lease, …)` for a module that only
##   listens;
## - `closeAsync(lease)` ends when nothing of the lease runs any more, and
##   `releaseAsync(binding)` when a remote binding is released, with the leases over it.
##
## Start a lease with one of them: with no route yet `handle` answers NOT_READY and opens
## the route behind it.

{.push raises: [], gcsafe.}

import results
import chronos/[asyncloop, timer]
import logos_sdk_common/iface/outcome
import logos_sdk_common/codegen/nimrt
import ../codegen/[confinedcalls, confinedrt, consumert]
import ./[lease, rcclient, remote]

export confinedcalls, lease, remote

type
  DoneFuture* = Future[Result[void, InvocationFailure]].Raising([])

  LeaseFailedProc* =
    proc(code: ErrorCode, user: pointer) {.nimcall, gcsafe, raises: [].}
    ## A renewal of `keepRenewed` failed.

func offThread(what: string): InvocationFailure =
  failure(
    ecNotReady,
    what &
      " runs on the module thread of the confined kit whose services the route set was made from",
  )

# Calls -----------------------------------------------------------------------------

type LeaseCall[Q, R] = ref object ## One `invokeAsync`: the module thread's only.
  fut: InvokeFuture[R]
  lease: RouteLease
  request: Q
  timeoutMs: uint64
  handle: RouteHandle ## held until `call` is prepared, then kept by the call
  call: PreparedCall
  again: bool ## this is the second attempt
  outcome: Result[R, InvocationFailure] ## the last one, while the call is released
  cancelled: bool

proc finish[Q, R](s: LeaseCall[Q, R]) =
  ## The end, once: nothing refers to the request any more.
  wipeTyped(s.request)
  s.lease.dropLease()
  if not s.fut.finished():
    s.fut.complete(s.outcome)
  GC_unref(s)

proc start[Q, R](s: LeaseCall[Q, R], h: RouteHandle)

proc onHandle[Q, R](
    r: Result[RouteHandle, InvocationFailure], user: pointer
) {.nimcall, gcsafe, raises: [].} =
  let s = cast[LeaseCall[Q, R]](user)
  if s.cancelled:
    s.outcome = Result[R, InvocationFailure].err(
      failure(ecCancelled, "invokeAsync was cancelled")
    )
    s.finish()
  elif r.isOk:
    s.start(r.unsafeGet)
  else:
    if not s.again: # else the first failure stands (R7)
      s.outcome = Result[R, InvocationFailure].err(r.unsafeError)
    s.finish()

proc retries[Q, R](s: LeaseCall[Q, R]): bool =
  ## [ROUTE-LEASE R7] Whether what the handle answered allows one more call.
  s.outcome.isErr and not s.again and not s.cancelled and
    retryIsSafe(s.outcome.unsafeError.code)

proc retry[Q, R](s: LeaseCall[Q, R], refused: RouteHandle) =
  s.again = true
  s.lease.takeLater(
    Need(ms: s.timeoutMs, refused: refused), onHandle[Q, R], cast[pointer](s)
  )

proc released[Q, R](arg: pointer) {.gcsafe, raises: [].} =
  ## After the completion has returned [SPEC INTERFACE l.2054].
  let s = cast[LeaseCall[Q, R]](arg)
  let c = s.call
  s.call = PreparedCall()
  discard c.release()
  if s.retries:
    s.retry(s.handle)
  else:
    s.finish()

proc onDone[Q, R](
    outcome: Result[R, InvocationFailure], user: pointer
) {.nimcall, gcsafe, raises: [].} =
  let s = cast[LeaseCall[Q, R]](user)
  s.outcome = outcome
  callSoon(released[Q, R], user)

proc startLater[Q, R](arg: pointer) {.gcsafe, raises: [].} =
  let s = cast[LeaseCall[Q, R]](arg)
  let h = s.handle
  if s.cancelled:
    s.finish()
  else:
    s.start(h)
  untake(h)

proc start[Q, R](s: LeaseCall[Q, R], h: RouteHandle) =
  mixin prepareInvoke
  s.handle = h
  if insideCallbackOf(h):
    # A handler of this route: the handle takes no call in it (the handler rule), and
    # takes this one once it has returned. That is no refusal, and costs no renewal.
    holdHandle(h)
    discard setTimer(Moment.fromNow(1.milliseconds), startLater[Q, R], cast[pointer](s))
    return
  let c = prepareInvoke(h, s.request, onDone[Q, R], cast[pointer](s), s.timeoutMs)
  if c.isErr:
    s.outcome = Result[R, InvocationFailure].err(c.unsafeError)
    if s.retries:
      s.retry(h)
    else:
      s.finish()
    return
  s.call = c.unsafeGet
  s.call.submit()

proc invokeAsync*[Q](lease: RouteLease, request: Q, timeoutMs = 0'u64): auto =
  ## [ROUTE-LEASE R7, R8] The method of `request`'s type through the lease, as a future of
  ## its outcome, on the module thread. It waits for a handle that has `timeoutMs` left,
  ## which is the call's deadline too (0: none; then a call may outlive the handle's
  ## session, so give one), and is made once more on another handle when that one refused it
  ## with a code that `retryIsSafe` allows.
  ##
  ## Cancelling the future asks the call's cancellation; the future then completes with the
  ## call's outcome. While it waits for a handle it completes with CANCELLED at once.
  mixin prepareInvoke, invoke
  type R = typeof(invoke(RouteHandle(nil), request).unsafeGet)
  let fut = InvokeFuture[R].init("invokeAsync", {FutureFlag.OwnCancelSchedule})
  if lease.isNil or not lease.dispatcher.onItsModuleThread:
    fut.complete(Result[R, InvocationFailure].err(offThread("invokeAsync")))
    return fut
  let known = lease.keepLease()
  if known.isErr:
    fut.complete(Result[R, InvocationFailure].err(known.unsafeError))
    return fut
  let s =
    LeaseCall[Q, R](fut: fut, lease: lease, request: request, timeoutMs: timeoutMs)
  GC_ref(s)
  fut.cancelCallback = proc(arg: pointer) {.gcsafe, raises: [].} =
    s.cancelled = true
    if not s.call.isNil:
      s.call.cancel() # its completion still comes, and completes the future
    elif not fut.finished():
      fut.complete(
        Result[R, InvocationFailure].err(
          failure(ecCancelled, "invokeAsync was cancelled")
        )
      )
  lease.takeLater(Need(ms: timeoutMs), onHandle[Q, R], cast[pointer](s))
  fut

# Renewals --------------------------------------------------------------------------

proc cancellable(fut: DoneFuture): DoneFuture =
  ## Its cancellation leaves the renewal alone, which is the lease's.
  fut.cancelCallback = proc(arg: pointer) {.gcsafe, raises: [].} =
    if not fut.finished():
      fut.complete(
        Result[void, InvocationFailure].err(
          failure(ecCancelled, "the wait for the renewal was cancelled")
        )
      )
  fut

proc onRenewal(
    r: Result[RouteHandle, InvocationFailure], user: pointer
) {.nimcall, gcsafe, raises: [].} =
  let fut = cast[DoneFuture](user)
  if not fut.finished():
    if r.isOk:
      fut.complete(Result[void, InvocationFailure].ok())
    else:
      fut.complete(Result[void, InvocationFailure].err(r.unsafeError))
  GC_unref(fut)

proc renewal(lease: RouteLease, kind: NeedKind, what: static string): DoneFuture =
  let fut = DoneFuture.init(what, {FutureFlag.OwnCancelSchedule})
  if lease.isNil or not lease.dispatcher.onItsModuleThread:
    fut.complete(Result[void, InvocationFailure].err(offThread(what)))
    return fut
  let known = lease.keepLease()
  if known.isErr:
    fut.complete(known)
    return fut
  GC_ref(fut)
  result = fut.cancellable
  lease.takeLater(Need(kind: kind), onRenewal, cast[pointer](fut))
  lease.dropLease()

proc renewNowAsync*(lease: RouteLease): DoneFuture =
  ## [ROUTE-LEASE R2; G1411] `renewNow` on the module thread: the future has the renewal's
  ## answer.
  lease.renewal(ndNow, "renewNowAsync")

proc renewIfDueAsync*(lease: RouteLease): DoneFuture =
  ## [ROUTE-LEASE R6] `renewIfDue` on the module thread, with the answer of the renewal that
  ## it began or found running; OK at once when none is due.
  lease.renewal(ndDue, "renewIfDueAsync")

proc keepRenewed*(
    lease: RouteLease,
    onFailed: LeaseFailedProc = nil,
    every: Duration = 1.seconds,
    user: pointer = nil,
) {.async: (raises: [CancelledError]).} =
  ## [ROUTE-LEASE R6] For a module that only listens: `renewIfDueAsync` every `every`, at
  ## most half of max(validity / 10, 5 s). `onFailed` hears each renewal that failed, with
  ## its code, and the loop goes on: a lost local route heals. It ends when cancelled, and
  ## when the lease is closed or over, which `onEnd` tells.
  while not lease.isDone:
    let r = await lease.renewIfDueAsync()
    if r.isErr and not lease.isDone and onFailed != nil:
      onFailed(r.unsafeError.code, user)
    await sleepAsync(every)

# Ends ------------------------------------------------------------------------------

proc onClosed(user: pointer) {.nimcall, gcsafe, raises: [].} =
  let fut = cast[DoneFuture](user)
  if not fut.finished():
    fut.complete(Result[void, InvocationFailure].ok())
  GC_unref(fut)

proc closeAsync*(lease: RouteLease): DoneFuture =
  ## [ROUTE-LEASE R8, R11] Closes the lease (`close`). The future ends when a handle that was
  ## being made is released and `close_route` was answered: the module's destroy may wait
  ## for it. It cannot be cancelled.
  let fut = DoneFuture.init("closeAsync", {FutureFlag.OwnCancelSchedule})
  if lease.isNil or not lease.dispatcher.onItsModuleThread:
    fut.complete(Result[void, InvocationFailure].err(offThread("closeAsync")))
    return fut
  let r = lease.close()
  if r.isErr:
    fut.complete(r)
    return fut
  GC_ref(fut)
  if not lease.whenClosed(onClosed, cast[pointer](fut)):
    onClosed(cast[pointer](fut))
  fut

proc onReleased(user: pointer, done: bool) {.nimcall, gcsafe, raises: [].} =
  if not done:
    return # the module is gone, and its futures with it
  onClosed(user)

proc releaseAsync*(binding: RemoteBinding): DoneFuture =
  ## [ROUTE-LEASE R11; G1409] `release` without holding the module thread: the leases over
  ## the binding end first, and their callbacks run. The future ends when the Runtime's
  ## release has returned, and cannot be cancelled.
  let fut = DoneFuture.init("releaseAsync", {FutureFlag.OwnCancelSchedule})
  GC_ref(fut)
  let r = binding.releaseLater(onReleased, cast[pointer](fut))
  if r.isErr:
    fut.complete(
      Result[void, InvocationFailure].err(
        failure(r.unsafeError.code, r.unsafeError.message)
      )
    )
    GC_unref(fut)
  fut

{.pop.}
