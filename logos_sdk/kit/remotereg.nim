## The registry of one module instance's `connect_remote` bindings [IMPL]
## (INTERFACE §5.2 l.3871-3899; Tier 5 step 5-7a-4, S1). `kit/remote` is the
## API a module uses. This is what the kit runtime keeps in each instance's
## `ModuleServices` (`codegen/kitrt`, `codegen/confinedrt`) and ends when the
## instance ends.
##
## - Each acquired binding is a `Gate`: the Runtime-owned binding the module
##   now owns, the count of its vtable operations that have not returned, and
##   its state (open, closing, released).
## - Each call prepared on a gate is a `PreparedNode` and each handler given
##   to it a `HandlerNode`. Their addresses are stable: they are the
##   trampolines' user data, and the Runtime keeps a prepared call by address.
## - A `RouteSet` over a gate is a `GateUser` of it: the binding's release ends the
##   set, and the leases it holds, first (ROUTE-LEASE R11).
## - A route lease's own threads (`startHelper`) and what it has to release in any
##   case (`Final`: a Runtime Control call in flight, a lease nobody closed) are
##   known here too, so that the module's stop finds them also when nobody closed
##   the lease or its set (ROUTE-LEASE R8).
## - `endRegistry` is the glue's part of IFC-0503 and IFC-0504. It joins the
##   helper threads, runs the `Final`s, then releases every call not yet released, then every binding not yet released, each
##   once, then frees the memory. It runs after the author's `destroyModule`
##   and before `_MODULE_destroy` returns, and before a failed `_MODULE_init`
##   returns that failure. Then nothing of the instance runs, so nothing it
##   frees is reachable.
##
## The C allocator, as for the kit's context: an instance may end on a thread
## other than the one that acquired its bindings, after that thread has exited.

{.push raises: [], gcsafe.}

import std/[atomics, locks, typedthreads]
import logos_sdk_common/abi/types
import logos_sdk_common/base/testhooks
import ../codegen/handover

testHooksMarker("remotereg")

proc cCalloc(n, size: csize_t): pointer {.importc: "calloc", header: "<stdlib.h>".}
proc cFree(p: pointer) {.importc: "free", header: "<stdlib.h>".}

type
  GateState* = enum
    gsOpen ## operations are admitted
    gsClosing
      ## `release` has begun: only its own operations are admitted, and it waits for
      ## the active ones
    gsReleased ## the Runtime's `release` has been called, once

  Gate* = object ## One acquired binding.
    binding*: LogosRuntimeControlBinding
      ## caller-owned; its vtable and state are the Runtime's
    admissionValidUntil*: uint64
      ## [SPEC INTERFACE §5.2] verified Open Admission deadline (Unix ms), or 0
      ## for Mutual Runtime Enrollment
    lock*: Lock
    idle*: Cond
      ## signalled when `active` drops to 0 while closing, `asking` to 0, or a user goes
    active*: int ## vtable operations on `binding` that have not returned
    state*: GateState
    calls*: ptr PreparedNode
    handlers*: ptr HandlerNode
    users*: ptr GateUser ## under `lock`: the route sets over it
    asking*: int ## under `lock`: threads that ask them something
    dispatch*: Dispatcher ## the instance's: a confined kit's module thread, or none
    registry*: pointer
    release*: ptr GateRelease ## under `lock`: a release that a confined thread runs
    next*: ptr Gate

  GateUserOps* = object
    ## [ROUTE-LEASE R11] What a binding's release asks of a route set over it. Never
    ## called under a lock.
    inside*: proc(user: pointer): bool {.nimcall, gcsafe, raises: [].}
      ## a callback of something it holds runs on this thread
    holdsLeases*: proc(user: pointer): bool {.nimcall, gcsafe, raises: [].}
      ## ending it takes more than this thread
    windDown*: proc(user: pointer, wait: bool): bool {.nimcall, gcsafe, raises: [].}
      ## Ends its leases, then the set. True once done. Without `wait` it is asked
      ## again after each `pokeGate`; with it, it returns at the end.

  GateUserEnds* = enum ## Who ends a route set over the binding, once.
    geNobody
    geOwner ## its `close`, which the binding's release waits for
    geBinding ## the binding's release

  GateUser* = object
    ops*: ptr GateUserOps
    user*: pointer
    ends*: GateUserEnds ## under the gate's lock
    next*, prev*: ptr GateUser

  GateDone* = proc(user: pointer, done: bool) {.nimcall, gcsafe, raises: [].}
    ## A release's end; not `done` when the module's stop came first.

  GateRelease* = object ## One release that runs as tasks of the module thread.
    task*: TaskNode
    gate*: ptr Gate
    posted*: bool ## under the gate's lock
    onDone*: GateDone
    user*: pointer

  Helper* = object ## One thread that `startHelper` started.
    thread: Thread[ptr Helper]
    run: proc(arg: pointer) {.nimcall, gcsafe, raises: [].}
    arg: pointer
    done: Atomic[bool]
    next: ptr Helper

  Final* = object ## What `endRegistry` ends when nothing else did.
    hold*: proc(f: ptr Final): bool {.nimcall, gcsafe, raises: [].}
      ## Under the registry's lock: keeps what `f` is part of until `run` lets it go.
      ## False once its last user frees it: that thread takes `f` out (`dropFinal`).
    run*: proc(f: ptr Final) {.nimcall, gcsafe, raises: [].} ## after a `hold`
    linked: bool
    next, prev: ptr Final

  PreparedNode* = object ## One call prepared on a gate.
    call*: LogosAsyncCall
    gate*: ptr Gate
    complete*: LogosAsyncCompleteFn ## the author's completion
    userData*: pointer
    released*: bool ## under the gate's lock
    next*: ptr PreparedNode

  HandlerNode* = object ## One event or subscription-end handler given to a gate.
    gate*: ptr Gate
    event*: LogosEventHandler
    ended*: LogosSubscriptionEndHandler
    userData*: pointer
    next*: ptr HandlerNode

  Registry* = object
    lock*: Lock
    gates*: ptr Gate
    helpers: ptr Helper ## under `lock`
    finals: ptr Final ## under `lock`
    dropped: Cond ## with `lock`: a final was taken out
    gone: Atomic[bool] ## the module's own destroy has run, or its creation has failed

proc newRegistry*(): pointer =
  ## A registry for one instance, or nil when memory ran out.
  let r = cast[ptr Registry](cCalloc(1, csize_t(sizeof(Registry))))
  if r != nil:
    initLock(r.lock)
    initCond(r.dropped)
  r

proc endModule*(r: pointer) =
  ## [ROUTE-LEASE R11, R12] The module's own destroy has run, or its creation has failed: a
  ## lease calls it no more, for what it uses may be freed. `endRegistry` begins with this.
  ## A confined module, whose threads end in between, has it on its thread right after its
  ## destroy.
  if r != nil:
    cast[ptr Registry](r).gone.store(true)

proc moduleGone*(r: pointer): bool =
  ## Whether `endModule` came. Not after `endRegistry`.
  r != nil and cast[ptr Registry](r).gone.load

proc newGate*(): ptr Gate =
  result = cast[ptr Gate](cCalloc(1, csize_t(sizeof(Gate))))
  if result != nil:
    initLock(result.lock)
    initCond(result.idle)

proc freeGate*(g: ptr Gate) =
  ## A gate with no nodes, never registered or already unlinked.
  deinitCond(g.idle)
  deinitLock(g.lock)
  cFree(g)

proc newNode*[T](): ptr T =
  cast[ptr T](cCalloc(1, csize_t(sizeof(T))))

proc freeNode*(p: pointer) =
  cFree(p)

proc register*(r: pointer, g: ptr Gate) =
  let reg = cast[ptr Registry](r)
  acquire(reg.lock)
  g.next = reg.gates
  reg.gates = g
  release(reg.lock)

# Operations on a gate ------------------------------------------------------------------

proc beginGate*(g: ptr Gate, own = false): bool =
  ## [SPEC INTERFACE l.3957, l.3960; IFC-0505, IFC-0507] One operation on the gate's binding begins.
  ## False once its release has begun, except for the release's `own` ones, which
  ## come before the Runtime's. A nil gate is the instance's own binding, which is
  ## never released. Pair with `endGate`.
  if g == nil:
    return true
  acquire(g.lock)
  result = g.state == gsOpen or (own and g.state == gsClosing)
  if result:
    inc g.active
  release(g.lock)

proc isOpen*(g: ptr Gate): bool =
  if g == nil:
    return true
  acquire(g.lock)
  result = g.state == gsOpen
  release(g.lock)

proc pokeGate*(g: ptr Gate) =
  ## Something that the gate's release may wait for has ended.
  if g == nil:
    return
  acquire(g.lock)
  let r = g.release
  let post = r != nil and not r.posted
  if post:
    r.posted = true
  release(g.lock)
  if post:
    discard g.dispatch.post(g.dispatch.context, addr r.task)

proc endGate*(g: ptr Gate) =
  if g == nil:
    return
  acquire(g.lock)
  dec g.active
  let idle = g.active == 0 and g.state == gsClosing
  if idle:
    broadcast(g.idle)
  release(g.lock)
  if idle:
    pokeGate(g)

proc addUser*(g: ptr Gate, u: ptr GateUser): bool =
  ## False once the gate's release has begun.
  acquire(g.lock)
  result = g.state == gsOpen
  if result:
    u.prev = nil
    u.next = g.users
    if g.users != nil:
      g.users.prev = u
    g.users = u
  release(g.lock)

proc closeUser*(g: ptr Gate, u: ptr GateUser): bool =
  ## [ROUTE-LEASE R11] Its owner closes the route set, and calls `removeUser` when that
  ## is done: a release of the binding waits until then, since the routes of the set's
  ## leases are to be closed by their names first. False when such a release has come to
  ## the set before, and ends it.
  acquire(g.lock)
  result = u.ends == geNobody
  if result:
    u.ends = geOwner
  release(g.lock)

proc nextUser*(g: ptr Gate, mayWait: bool, left: var bool): ptr GateUser =
  ## The next route set for the gate's release to end, or nil. Then `left` says whether
  ## one is there still, whose owner closes it: `removeUser` pokes the gate. With
  ## `mayWait` it waits for that.
  acquire(g.lock)
  while true:
    result = g.users
    while result != nil and result.ends == geOwner:
      result = result.next
    left = g.users != nil
    if result != nil or not left or not mayWait:
      break
    wait(g.idle, g.lock)
  if result != nil:
    result.ends = geBinding
  release(g.lock)

proc removeUser*(g: ptr Gate, u: ptr GateUser) =
  ## Its memory may go afterwards: no thread asks it anything any more.
  acquire(g.lock)
  while g.asking > 0:
    wait(g.idle, g.lock)
  if u.prev != nil:
    u.prev.next = u.next
  elif g.users == u:
    g.users = u.next
  if u.next != nil:
    u.next.prev = u.prev
  u.next = nil
  u.prev = nil
  broadcast(g.idle)
  release(g.lock)
  pokeGate(g)

# Helper threads and finals ------------------------------------------------------------

var thisHelper {.threadvar.}: ptr Helper ## on a helper thread, its own

proc helperMain(h: ptr Helper) {.thread.} =
  thisHelper = h
  h.run(h.arg)
  h.done.store(true, moRelease)

proc reapLocked(reg: ptr Registry): ptr Helper =
  ## Takes the helpers that have ended out of the list, for a join.
  var at = addr reg.helpers
  while at[] != nil:
    let h = at[]
    if h.done.load(moAcquire):
      at[] = h.next
      h.next = result
      result = h
    else:
      at = addr h.next

proc joinAll(first: ptr Helper) =
  var h = first
  while h != nil:
    let next = h.next
    joinThread(h.thread)
    cFree(h)
    h = next

proc startHelper*(
    r: pointer, run: proc(arg: pointer) {.nimcall, gcsafe, raises: [].}, arg: pointer
): bool =
  ## [ROUTE-LEASE R8] Runs `run(arg)` on a thread of its own, which `endRegistry`
  ## joins. False when no thread could be started.
  let reg = cast[ptr Registry](r)
  if reg == nil:
    return false
  let h = cast[ptr Helper](cCalloc(1, csize_t(sizeof(Helper))))
  if h == nil:
    return false
  h.run = run
  h.arg = arg
  acquire(reg.lock)
  let ended = reapLocked(reg)
  # Under the lock: whoever joins finds the thread started.
  result =
    try:
      createThread(h.thread, helperMain, h)
      true
    except ResourceExhaustedError:
      false
  if result:
    h.next = reg.helpers
    reg.helpers = h
  release(reg.lock)
  if not result:
    cFree(h)
  joinAll(ended)

when defined(lcnTestHooks):
  var finalsPause*: proc(what: cstring) {.nimcall, gcsafe, raises: [].}
    ## Test hook, for what must not meet: "run" before `endRegistry` runs a final and
    ## "ran" after it, "wait" before it waits for one that another thread is freeing (this
    ## one under the registry's lock), "drop" before `dropFinal` takes one out. Three are in
    ## `kit/lease`: "enter" before a use takes its reference, under the leases' lock,
    ## "forget" before a set's close gives up its own, and "last" when the last has gone.

template pauseAt*(what: static cstring) =
  when defined(lcnTestHooks):
    {.cast(gcsafe).}:
      if finalsPause != nil:
        finalsPause(what)

proc addFinal*(r: pointer, f: ptr Final) =
  ## `f.run` is called by `endRegistry`, unless `dropFinal` came first.
  let reg = cast[ptr Registry](r)
  if reg == nil:
    return
  acquire(reg.lock)
  f.prev = nil
  f.next = reg.finals
  if reg.finals != nil:
    reg.finals.prev = f
  reg.finals = f
  f.linked = true
  release(reg.lock)

proc unlinkLocked(reg: ptr Registry, f: ptr Final) =
  if not f.linked:
    return
  f.linked = false
  if f.prev != nil:
    f.prev.next = f.next
  else:
    reg.finals = f.next
  if f.next != nil:
    f.next.prev = f.prev

proc dropFinal*(r: pointer, f: ptr Final) =
  ## `endRegistry` does not run `f` any more, unless it has taken it.
  let reg = cast[ptr Registry](r)
  if reg == nil:
    return
  pauseAt("drop")
  acquire(reg.lock)
  reg.unlinkLocked(f)
  broadcast(reg.dropped)
  release(reg.lock)

proc joinHelpers*(r: pointer): bool =
  ## Joins every helper, those that they start included. False on one of them, which
  ## it leaves out.
  let reg = cast[ptr Registry](r)
  result = true
  while true:
    acquire(reg.lock)
    var others: ptr Helper = nil
    var at = addr reg.helpers
    while at[] != nil:
      let h = at[]
      if h == thisHelper:
        result = false
        at = addr h.next
      else:
        at[] = h.next
        h.next = others
        others = h
    release(reg.lock)
    if others == nil:
      return
    joinAll(others)

proc endRegistry*(r: pointer) =
  ## [SPEC INTERFACE l.3891-3892, l.2005; IFC-0503, IFC-0504] Every call and
  ## every binding the instance has not released, released once, then the
  ## memory. Called once, when no operation of the instance runs.
  if r == nil:
    return
  let reg = cast[ptr Registry](r)
  endModule(r)
  # [ROUTE-LEASE R8] First the threads, which use the bindings; what they had still to
  # do on the module thread is dropped where they post it. Then what nobody ended.
  discard joinHelpers(r)
  while true:
    acquire(reg.lock)
    var f = reg.finals
    while f != nil and not f.hold(f):
      # A use on another thread was its last, and frees it: it needs the registry for that.
      pauseAt("wait")
      wait(reg.dropped, reg.lock)
      f = reg.finals
    if f != nil:
      reg.unlinkLocked(f)
    release(reg.lock)
    if f == nil:
      break
    pauseAt("run")
    f.run(f)
    pauseAt("ran")
  # Those that a use on another thread started until its lease ended here. No lease can
  # start one now.
  discard joinHelpers(r)
  var g = reg.gates
  while g != nil:
    let nextGate = g.next
    if g.release != nil:
      g.release.onDone(g.release.user, false)
      cFree(g.release)
    var c = g.calls
    while c != nil:
      let nextCall = c.next
      if not c.released and c.call.vtable != nil:
        c.call.vtable.release(addr c.call)
      cFree(c)
      c = nextCall
    if g.state != gsReleased:
      # Also one whose release the stop has cut short.
      g.state = gsClosing
      g.binding.vtable.release(addr g.binding)
    g.state = gsReleased
    var h = g.handlers
    while h != nil:
      let nextHandler = h.next
      cFree(h)
      h = nextHandler
    freeGate(g)
    g = nextGate
  deinitCond(reg.dropped)
  deinitLock(reg.lock)
  cFree(reg)

{.pop.}
