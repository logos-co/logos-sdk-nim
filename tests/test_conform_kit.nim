## SDK-2b proof on Nim kits (stepSDK-plan §6.2; DECISIONS G130, G337, G339) [IMPL]:
## drives the built Nim kit shared libraries through `lcn-conform`'s by-path
## runner (`logos_sdk_common/testing/conform/runner`), proving every applicable
## §6.2 row on the Nim kits first (including G337's 64-event and 1 MiB publish
## bounds, G437 destroy order, G338 outstanding invocations, Nim kit child-abort
## fatal path, full-width C typed calls, 5-order consumer stand-in, and coload).

when not defined(posix):
  import unittest2
  suite "lcn-conform on Nim kits (POSIX only)":
    test "skipped on non-POSIX":
      skip()
else:
  import std/[os, sequtils, strutils]
  import unittest2
  import results
  import logos_sdk_common/codegen/describe
  import logos_sdk_common/iface/accept
  import logos_sdk_common/testing/[standin, testdirs]
  import logos_sdk_common/testing/conform/runner
  import logos_sdk/testing/kitbuild

  # Child entry point before building any shared libraries.
  dispatchChildIfSet()

  let
    commonGenDir = commonSrcDir / "logos_sdk_common/testing/generated"
    metricsIfacePath = commonSrcDir / "spec/mirrors/IFC/3.9.2.interface.cddl"

  proc writeTempDesc(name: string, bytes: seq[byte]): string =
    result = scratchBase() / ("lcn_conform_" & name & ".lcnbd")
    var text = newString(bytes.len)
    for i, b in bytes:
      text[i] = char(b)
    writeFile(result, text)

  let
    meterPath = buildKitLibrary("meter_impl.nim", "cfmeter", exports = "meter_module")
    sensorPath =
      buildKitLibrary("sensor_impl.nim", "cfsensor", exports = "sensor_module")
    shapesPath =
      buildKitLibrary("shapes_impl.nim", "cfshapes", exports = "shapes_module")
    metricsOnlyPath = buildKitLibrary(
      "metrics_only_impl.nim", "cfmetricsonly", exports = "metrics_only_module"
    )
    idlePath = buildKitLibrary("idle_impl.nim", "cfidle", exports = "idle_module")
    watchPath = buildKitLibrary("watch_impl.nim", "cfwatch", exports = "watch_module")
    probePath = buildKitLibrary(
      "conform_probe_impl.nim", "cfprobe", exports = "conform_probe_module"
    )
    routeWaitPath =
      buildKitLibrary("route_wait_impl.nim", "cfroutewait", exports = "meter_module")
    oneInstancePath = buildKitLibrary(
      "one_instance_impl.nim", "cfoneinstance", exports = "meter_module"
    )
    metricsOnlyDesc = writeTempDesc(
      "metrics_only_module",
      describe(
        described(
          acceptBinding(
            "metrics_only_module", Opt.none(string), @[readFile(metricsIfacePath)]
          ).get
        )
      ).get,
    )
    idleDesc = writeTempDesc(
      "idle_module",
      describe(described(acceptBinding("idle_module", Opt.none(string), @[]).get)).get,
    )

  proc assertAllPassed(rows: seq[RowResult], expectedPassRows: openArray[string]) =
    var passedRows: seq[string]
    for r in rows:
      checkpoint r.row & " [" & $r.status & "]: " & r.detail
      check r.status != rsFail
      if r.status == rsPass:
        passedRows.add(r.row)
    for want in expectedPassRows:
      checkpoint "expected passing row: " & want
      check want in passedRows

  suite "lcn-conform: by-path conformance on Nim kit libraries (SDK-2b, G130) [IMPL]":
    test "conform_probe_module (confined): exports, call_surface, init, dispatch, diagnostics, async_provider, publish (G337 64-event + 1 MiB), destroy_order, outstanding_invocations, fatal abort":
      let rows = runCheckSuite(
        CheckConfig(
          libPath: probePath,
          moduleName: "conform_probe_module",
          descPath: commonGenDir / "conform_probe_module.lcnbd",
          deadlineMs: 60_000,
        )
      )
      assertAllPassed(
        rows,
        [
          "exports", "call_surface", "init", "dispatch", "diagnostics",
          "async_provider", "publish", "destroy_order", "outstanding_invocations",
          "panics",
        ],
      )

    test "meter_module, sensor_module, shapes_module, metrics_only_module, idle_module pass lcn-conform (with C full-width typed harness and validation vectors)":
      assertAllPassed(
        runCheckSuite(
          CheckConfig(
            libPath: meterPath,
            moduleName: "meter_module",
            descPath: commonGenDir / "meter_module.lcnbd",
            deadlineMs: 60_000,
          )
        ),
        ["exports", "call_surface", "init", "dispatch", "diagnostics", "typed"],
      )
      assertAllPassed(
        runCheckSuite(
          CheckConfig(
            libPath: sensorPath,
            moduleName: "sensor_module",
            descPath: commonGenDir / "sensor_module.lcnbd",
            deadlineMs: 60_000,
          )
        ),
        ["exports", "call_surface", "init", "dispatch", "diagnostics", "typed"],
      )
      assertAllPassed(
        runCheckSuite(
          CheckConfig(
            libPath: shapesPath,
            moduleName: "shapes_module",
            descPath: commonGenDir / "shapes_module.lcnbd",
            deadlineMs: 60_000,
          )
        ),
        ["exports", "call_surface", "init", "dispatch", "diagnostics", "typed"],
      )
      assertAllPassed(
        runCheckSuite(
          CheckConfig(
            libPath: metricsOnlyPath,
            moduleName: "metrics_only_module",
            descPath: metricsOnlyDesc,
            deadlineMs: 60_000,
          )
        ),
        ["exports", "call_surface", "init", "dispatch", "diagnostics", "typed"],
      )
      assertAllPassed(
        runCheckSuite(
          CheckConfig(
            libPath: idlePath,
            moduleName: "idle_module",
            descPath: idleDesc,
            deadlineMs: 60_000,
          )
        ),
        ["exports", "call_surface", "init"],
      )

    test "consumer conformance: watch_module against meter_module across all 5 standin orders and coload":
      assertAllPassed(
        runConsumerSuite(
          watchPath,
          "watch_module",
          meterPath,
          "meter_module",
          {Order.low .. Order.high},
          checkDeliveryBound = false,
          deadlineMs = 120_000,
        ),
        [
          "consumer[runtime]", "consumer[endFirst]", "consumer[endLast]",
          "consumer[endWithin]", "consumer[inline]",
        ],
      )
      assertAllPassed(
        runColoadSuite(meterPath, "meter_module", shapesPath, "shapes_module"),
        ["coload[A->B]", "coload[B->A]"],
      )

  # `route_refusal` (Fable's conform-route-refusal decision §4): the row's own
  # tests, each with a control. `route_wait_impl` asks for a route as its
  # state directory's `route.mode` says.

  proc refusalRows(mode: string): seq[RowResult] =
    let dir = scratchBase() / ("route_refusal_" & (if mode.len > 0: mode else: "none"))
    createDir(dir)
    if mode.len > 0:
      writeFile(dir / "route.mode", mode & "\n")
    result = runCheckSuite(
      CheckConfig(
        libPath: routeWaitPath,
        moduleName: "meter_module",
        descPath: commonGenDir / "meter_module.lcnbd",
        stateDir: dir,
        onlyRows: @["route_refusal"],
        deadlineMs: 60_000,
      )
    )
    for r in result:
      checkpoint mode & ": " & r.row & " [" & $r.status & "]: " & r.detail

  proc refusal(rows: seq[RowResult]): seq[RowResult] =
    for r in rows:
      if r.row.startsWith("route_refusal["):
        result.add(r)

  proc allFail(rows: seq[RowResult], why: varargs[string]): bool =
    ## Both codes' rows failed, each naming one of `why`.
    let r = refusal(rows)
    if r.len != RefusalCodes.len:
      return false
    for x in r:
      if x.status != rsFail:
        return false
      var named = false
      for w in why:
        if w in x.detail:
          named = true
      if not named:
        return false
    true

  proc allPass(rows: seq[RowResult]): bool =
    let r = refusal(rows)
    r.len == RefusalCodes.len and r.allIt(it.status == rsPass and it.refused > 0)

  let asksFromItsThread = refusalRows("thread")

  suite "lcn-conform route_refusal: a module whose route requests are refused (Fable's conform-route-refusal decision) [IMPL]":
    test "a module that asks from its own thread in _MODULE_init passes, with NOT_READY and with NOT_AUTHORISED; control: one whose destroy sleeps out its wait fails check 4":
      check allPass(asksFromItsThread)
      for r in refusal(asksFromItsThread):
        check "checks 2 and 3 on 1 of 1 declared method(s)" in r.detail
        check "(1 answer(s) checked against the description)" in r.detail
        check "not counted as passed" notin r.detail
        check r.unchecked == 0
        check "no request in the " & $LateAskMs & " ms after _MODULE_destroy" in r.detail
      check refusedTotal(asksFromItsThread) > 0
      check allFail(refusalRows("sleepy"), "past its deadline: _MODULE_destroy")
      # `sleepy`'s destroy lasts about 20 s, so it fails check 4 only while the
      # bound stays far below that; a raised bound would no longer show here.
      check RefusalDestroyMs == 2_000

    test "a module that fails _MODULE_init on the refusal fails check 1; control: the module that asks from its thread passes it":
      check allFail(refusalRows("fail"), "check 1: _MODULE_init failed")
      check allPass(asksFromItsThread)

    test "a module that answers NOT_READY from a method while it waits fails check 3; control: one that answers LOGOS_OK with `waiting` passes":
      check allFail(refusalRows("notready"), "check 3: read answered NOT_READY")
      check allPass(asksFromItsThread)

    test "a module that leaves its thread asking after _MODULE_destroy fails check 5; control: one that joins it passes":
      check allFail(
        refusalRows("leak"),
        "after its _MODULE_destroy returned",
        "still inside the binding when _MODULE_destroy returned",
      )
      check allPass(asksFromItsThread)

    test "a module that asks for no route is not applicable, which is not a pass, and runs once; control: one that asks passes":
      let rows = refusal(refusalRows(""))
      check rows.len == RefusalCodes.len
      check rows.allIt(it.status == rsSkip and it.refused == 0)
      # [Fable's code review R1, C2] Not watched after destroy, and the
      # second code's row is the first's.
      check rows[0].detail ==
        "not applicable: no route request within " & $FirstAskMs & " ms of _MODULE_init"
      check rows[1].detail ==
        "not applicable: as route_refusal[NOT_READY], which saw no route request " &
        "at all; not run again"
      check allPass(asksFromItsThread)

    test "a module whose first route request comes after the row's first wait is not applicable, and the row says one came later; control: one that asks from _MODULE_init passes (R1)":
      let rows = refusal(refusalRows("lazy"))
      check rows.len == RefusalCodes.len
      for r in rows:
        check r.status == rsSkip
        check r.refused == 1
        check r.unchecked == 0
        check r.detail ==
          "not applicable: no route request within " & $FirstAskMs &
          " ms of _MODULE_init; 1 came later, so checks 2, 3 and 4 do not hold it"
      check allPass(asksFromItsThread)

  # The `init` row's item 7 (Fable's chat-module-one-per-process decision
  # N1-N3): four inits started together; in the declared one-instance mode,
  # exactly one of them succeeds.

  proc initRow(lib: string, oneInstance: bool, guard = ""): RowResult =
    var dir = ""
    if guard.len > 0:
      dir = scratchBase() / ("init_guard_" & guard)
      createDir(dir)
      writeFile(dir / "instance.guard", guard & "\n")
    let rows = runCheckSuite(
      CheckConfig(
        libPath: lib,
        moduleName: "meter_module",
        descPath: commonGenDir / "meter_module.lcnbd",
        stateDir: dir,
        onlyRows: @["init"],
        deadlineMs: 60_000,
        oneInstance: oneInstance,
      )
    )
    for r in rows:
      checkpoint $oneInstance & ": " & r.row & " [" & $r.status & "]: " & r.detail
      if r.row == "init":
        return r
    RowResult(row: "init", status: rsFail, detail: "no init row")

  suite "lcn-conform init row, item 7: inits started together, and the declared one-instance mode [IMPL]":
    test "an ordinary kit passes item 7 with its four inits started together; control: it fails in the declared one-instance mode":
      let plain = initRow(meterPath, oneInstance = false)
      check plain.status == rsPass
      check "item 7: 4 inits started together, 4 distinct contexts" in plain.detail
      let declared = initRow(meterPath, oneInstance = true)
      check declared.status == rsFail
      check "more than one of 4 concurrent inits succeeded" in declared.detail

    test "a one-instance kit passes in the declared mode, and the report says so; control: it fails in the default mode":
      let declared = initRow(oneInstancePath, oneInstance = true)
      check declared.status == rsPass
      check "item 7 in the declared one-instance mode (--one-instance): 1 of 4" in
        declared.detail
      check "one instance per process: another instance of this module lives" in
        declared.detail
      check "the live context answered read (valid vector" in declared.detail
      let plain = initRow(oneInstancePath, oneInstance = false)
      check plain.status == rsFail
      check "concurrent init failed" in plain.detail

    test "a one-instance kit whose guard is not atomic fails the declared mode: the four inits overlap; control: the kit with its compare-and-swap passes (R3)":
      let racy = initRow(oneInstancePath, oneInstance = true, guard = "racy")
      check racy.status == rsFail
      check "more than one of 4 concurrent inits succeeded" in racy.detail
      check initRow(oneInstancePath, oneInstance = true).status == rsPass
