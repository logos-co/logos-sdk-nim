## A `meter_module` that allows one live instance per process, for
## lcn-conform's declared one-instance mode (`--one-instance`; Fable's
## chat-module-one-per-process decision N1) and its self-tests [IMPL].
##
## `initModule` refuses while an instance lives, with a message that names the
## rule; `destroyModule` ends it, so the next init succeeds. The claim is one
## compare-and-swap, so of inits that overlap exactly one wins. `read`
## answers as `meter_impl`'s default channel does: `ch<c>`, value `10 c`.

{.used.} # imported by the tests for the C symbols it exports
import std/atomics
import ../generated/meter_module_kit

type OneInstance* = ref object

var live: Atomic[bool] ## an instance lives in this process

proc initModule(
    _: type OneInstance, init: ModuleInit
): Result[OneInstance, InvocationFailure] =
  var free = false
  if not live.compareExchange(free, true):
    return err(
      moduleError("one instance per process: another instance of this module lives")
    )
  ok(OneInstance())

proc destroyModule(m: OneInstance) =
  live.store(false)

proc `read`(
    m: OneInstance, request: MeterReadRequest
): Result[MeterReadResponse, InvocationFailure] =
  let c = request.channel
  ok(MeterReadResponse(label: "ch" & $c, reading: MeterReading(value: uint64(c) * 10)))

exportMeterModule(OneInstance)
