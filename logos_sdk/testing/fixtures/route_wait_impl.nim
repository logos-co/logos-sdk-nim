## A `meter_module` that asks for a route from `_MODULE_init`, for
## lcn-conform's `route_refusal` row and its self-tests (logos-sdk-common
## `testing/conform/runner.nim`; Fable's conform-route-refusal decision §4)
## [IMPL]. The file `route.mode` in its state directory says how:
##
## - `thread`: init starts a thread that asks for a route every 100 ms until
##   it has one; `destroyModule` wakes and joins it. What a module should do.
## - `fail`: init asks once, itself, and fails on the refusal.
## - `notready`: as `thread`, and `read` answers NOT_READY while it waits.
## - `leak`: as `thread`, but `destroyModule` leaves the thread asking.
## - `sleepy`: as `thread`, but the thread sleeps 20 s between requests and
##   `destroyModule` waits for it to wake. Its destroy lasts 20 s less the
##   time from the last refusal to destroy's start (0.5 s under a sanitizer
##   on a fast host, more on a CI runner). That outlasts the row's 2 s bound
##   for any gap below 18 s, where a 5 s sleep could end with it, and stays
##   10 s clear of bypath's 30 s entry deadline, the bound destroy gets when
##   the first request came too late for the row's first wait.
## - `lazy`: init asks for nothing; the first `read` asks once, itself, after
##   the row's first wait (Fable's conform-route-refusal code review, R1).
## - no file, or anything else: it asks for no route.
##
## While it waits, `read` answers LOGOS_OK with the label `waiting` and the
## reading 0 (in `notready`, NOT_READY); any other time as `meter_impl`'s
## default channel does: `ch<c>`, value `10 c`.

{.used.} # imported by the tests for the C symbols it exports
import std/[atomics, os, strutils]
import ../generated/meter_module_kit
import ../../kit/routes

type
  Mode = enum
    none
    thread
    fail
    notready
    leak
    sleepy
    lazy

  Waiting = object ## shared with the asking thread; never freed by a `leak`
    stop: Atomic[bool]
    routed: Atomic[bool]
    asked: Atomic[int]

  Asker = object
    services: ModuleServices
    waiting: ptr Waiting
    pauseMs: int
    woken: bool ## `destroyModule` cuts the pause short

  RouteWait* = ref object
    mode: Mode
    services: ModuleServices ## `lazy`'s, for its one request
    waiting: ptr Waiting
    asker: ptr Thread[Asker] ## shared: a `leak` leaves it running

const OtherRoot = block: # a contract root of 32 bytes; no provider has it
  var r: ContractRoot
  for i in 0 ..< r.len:
    r[i] = uint8(i + 1)
  r

proc modeOf(stateDir: Opt[string]): Mode =
  if stateDir.isNone:
    return none
  let text =
    try:
      readFile(stateDir.get / "route.mode").strip
    except CatchableError:
      return none
  case text
  of "thread": thread
  of "fail": fail
  of "notready": notready
  of "leak": leak
  of "sleepy": sleepy
  of "lazy": lazy
  else: none

proc ask(services: ModuleServices, w: ptr Waiting): Result[void, InvocationFailure] =
  ## One route request, through a set of its own.
  w.asked += 1
  let s = ?newRouteSet(services)
  let opened = s.openRoute(OtherRoot, [0xA0'u8])
  discard s.close()
  if opened.isErr:
    return err(opened.error)
  w.routed.store(true)
  ok()

proc asking(a: Asker) {.thread.} =
  while not a.waiting.stop.load:
    if ask(a.services, a.waiting).isOk:
      return
    if a.woken:
      var slept = 0
      while slept < a.pauseMs and not a.waiting.stop.load:
        sleep(10)
        slept += 10
    else:
      sleep(a.pauseMs)

proc initModule(
    _: type RouteWait, init: ModuleInit
): Result[RouteWait, InvocationFailure] =
  let m = RouteWait(mode: modeOf(init.stateDir), services: init.services)
  m.waiting = createShared(Waiting)
  case m.mode
  of none, lazy:
    discard
  of fail:
    ?ask(init.services, m.waiting)
  of thread, notready, leak, sleepy:
    let a = Asker(
      services: init.services,
      waiting: m.waiting,
      pauseMs: (if m.mode == sleepy: 20_000 else: 100),
      woken: m.mode != sleepy,
    )
    m.asker = createShared(Thread[Asker])
    try:
      createThread(m.asker[], asking, a)
    except CatchableError as e:
      freeShared(m.asker)
      m.asker = nil
      return err(moduleError("no asking thread: " & e.msg))
  ok(m)

proc destroyModule(m: RouteWait) =
  if m.mode == leak:
    return # the thread goes on asking, with what it was given
  if not m.asker.isNil:
    m.waiting.stop.store(true)
    joinThread(m.asker[])
    freeShared(m.asker)
  freeShared(m.waiting)

proc `read`(
    m: RouteWait, request: MeterReadRequest
): Result[MeterReadResponse, InvocationFailure] =
  let c = request.channel
  if m.mode == lazy and m.waiting.asked.load == 0:
    discard ask(m.services, m.waiting) # refused: it answers `waiting`
  if m.mode != none and not m.waiting.routed.load:
    if m.mode == notready:
      return err(failure(ecNotReady, "waiting for its route"))
    return ok(MeterReadResponse(label: "waiting", reading: MeterReading(value: 0)))
  ok(MeterReadResponse(label: "ch" & $c, reading: MeterReading(value: uint64(c) * 10)))

exportMeterModule(RouteWait)
