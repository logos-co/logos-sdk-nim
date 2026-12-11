## A `meter_module` that allows one live instance per process, for
## lcn-conform's declared one-instance mode (`--one-instance`; Fable's
## chat-module-one-per-process decision N1) and its self-tests [IMPL].
##
## `initModule` refuses while an instance lives, with a message that names the
## rule; `destroyModule` ends it, so the next init succeeds. The claim is one
## compare-and-swap, so of inits that overlap exactly one wins. `read`
## answers as `meter_impl`'s default channel does: `ch<c>`, value `10 c`.
##
## With `racy` in the file `instance.guard` in its state directory, the
## guard is not atomic: it reads the flag, sleeps 300 ms, then sets it. Inits
## one after another still see one live instance; inits that overlap all
## succeed. It is the control for item 7's inits started together (Fable's
## conform-route-refusal code review, R3).

{.used.} # imported by the tests for the C symbols it exports
import std/[atomics, os, strutils]
import ../generated/meter_module_kit

type OneInstance* = ref object

var live: Atomic[bool] ## an instance lives in this process

proc racy(stateDir: Opt[string]): bool =
  if stateDir.isNone:
    return false
  try:
    readFile(stateDir.get / "instance.guard").strip == "racy"
  except CatchableError:
    false

proc initModule(
    _: type OneInstance, init: ModuleInit
): Result[OneInstance, InvocationFailure] =
  const refused = "one instance per process: another instance of this module lives"
  if racy(init.stateDir):
    if live.load:
      return err(moduleError(refused))
    sleep(300) # wide, so four inits started together overlap on a loaded runner
    live.store(true)
    return ok(OneInstance())
  var free = false
  if not live.compareExchange(free, true):
    return err(moduleError(refused))
  ok(OneInstance())

proc destroyModule(m: OneInstance) =
  live.store(false)

proc `read`(
    m: OneInstance, request: MeterReadRequest
): Result[MeterReadResponse, InvocationFailure] =
  let c = request.channel
  ok(MeterReadResponse(label: "ch" & $c, reading: MeterReading(value: uint64(c) * 10)))

exportMeterModule(OneInstance)
