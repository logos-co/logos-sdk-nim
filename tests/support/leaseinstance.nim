## Test support for the route lease: a confined module instance over a mock Runtime
## (`leasemock`), whose test code runs on its module thread, also under refc: a step gets
## the shared record, and says by `must` what does not hold.

{.push raises: [], gcsafe.}

import std/[atomics, os]
import results
import logos_sdk/kit/confinedlease
import logos_sdk/codegen/[confinedrt, kitrt]
import logos_sdk_common/testing/kitruntime
import ./leaseseen

export confinedlease, leaseseen

type
  Step* = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].}
  AsyncStep* =
    proc(s: ptr Seen): Future[void] {.nimcall, async: (raises: [CancelledError]).}

  Instance* = object
    ctx: ptr LogosModuleContext
    services*: ModuleServices
    seen*: ptr Seen

  Posted = object
    fn: Step
    asyncFn: AsyncStep
    seen: ptr Seen
    ran: Atomic[bool]

var
  madeServices: ModuleServices ## of the instance that is being made
  atDestroy: tuple[own, after: Step, seen: ptr Seen]
    ## in the module's own destroy, and right after it
  failures*: Atomic[int]

template must*(cond: untyped) =
  ## A check on any thread.
  if not cond:
    failures += 1
    try:
      let at = instantiationInfo()
      stderr.writeLine(at.filename & "(" & $at.line & "): must fail: " & astToStr(cond))
    except IOError:
      discard

proc create(
    init: ModuleInit
): Future[Result[pointer, InvocationFailure]] {.async: (raises: []).} =
  {.cast(gcsafe).}:
    madeServices = init.services
  Result[pointer, InvocationFailure].ok(cast[pointer](1))

proc disposed(p: pointer): FutureBase {.nimcall, gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    if atDestroy.own != nil:
      atDestroy.own(atDestroy.seen)
  nil

proc released(p: pointer) {.nimcall, gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    if atDestroy.after != nil:
      atDestroy.after(atDestroy.seen)

proc newInstance*(rc: ptr MockRc): Instance =
  var inp = kitruntime.input()
  inp.runtimeControl = addr rc.binding
  let r = confinedInit(addr inp, addr result.ctx, false, create)
  doAssert int(r.code) == 0 and result.ctx != nil
  {.cast(gcsafe).}:
    result.services = madeServices
  result.seen = newSeen(rc)

proc destroy*(i: var Instance, own: Step = nil, after: Step = nil) =
  ## `own` is the module's own destroy; `after` runs as the kit lets go of the module.
  {.cast(gcsafe).}:
    atDestroy = (own, after, i.seen)
  confinedDestroy(i.ctx, disposed, released)
  i.ctx = nil

proc runStep(payload: pointer) {.lcnModuleThread.} =
  let p = cast[ptr Posted](payload)
  p.fn(p.seen)
  p.ran.store(true)

proc ranStep(p: ptr Posted) {.async: (raises: []).} =
  try:
    await p.asyncFn(p.seen)
  except CancelledError:
    must(false)
  p.ran.store(true)

proc runAsyncStep(payload: pointer) {.lcnModuleThread.} =
  asyncSpawn ranStep(cast[ptr Posted](payload))

proc start*(i: Instance, fn: Step): ptr Posted =
  ## `fn` on the module thread, soon.
  result = keep(Posted)
  result.fn = fn
  result.seen = i.seen
  i.services.poster.post(entered(runStep), result)

proc start*(i: Instance, fn: AsyncStep): ptr Posted =
  result = keep(Posted)
  result.asyncFn = fn
  result.seen = i.seen
  i.services.poster.post(entered(runAsyncStep), result)

proc ended*(p: ptr Posted, ms = 10_000): bool =
  ## Whether it has run, soon.
  for _ in 0 ..< ms div 2:
    if p.ran.load:
      return true
    sleep(2)
  p.ran.load

proc run*(i: Instance, fn: Step) =
  must i.start(fn).ended

proc runAsync*(i: Instance, fn: AsyncStep) =
  must i.start(fn).ended

proc settle*(i: Instance) =
  ## What is queued for the module thread now has run.
  i.run(
    proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
      discard
  )

{.pop.}
