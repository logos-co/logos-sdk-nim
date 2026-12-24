## The route lease on Nim kits (logos-sdk-common docs/ROUTE-LEASE.md R10; DECISIONS
## G1400-G1413) [IMPL]: every lease row of `lcn-conform`, under each order of the
## stand-in's end reports.
##
## - `watch_impl.nim`, the plain kit: `--lease`, and `--lease-remote` over a binding that
##   `connect_remote` gave;
## - `kit/watch_confined_impl.nim`, the confined kit: `--lease-confined`, on its module
##   thread.

when not defined(posix):
  import unittest2
  suite "lcn-conform lease rows on Nim kits (POSIX only)":
    test "skipped on non-POSIX":
      skip()
else:
  import std/[os, sequtils, strutils]
  import unittest2
  import logos_sdk_common/testing/[standin, testdirs]
  import logos_sdk_common/testing/conform/runner
  import logos_sdk/testing/kitbuild

  # Child entry point before building any shared libraries.
  dispatchChildIfSet()

  let
    meterPath =
      buildKitLibrary("meter_impl.nim", "leasemeter", exports = "meter_module")
    watchPath =
      buildKitLibrary("watch_impl.nim", "leasewatch", exports = "watch_module")
    confinedPath = block:
      var tree = kitTree()
      tree.generated = @[absolutePath(sdkGeneratedDir / "confined")]
      buildKitLibraryIn(
        tree, "watch_confined_impl.nim", "leasewatchc", exports = "watch_module"
      )

  proc rowsOf(
      watch: string, lease = false, confined = false, remote = false
  ): seq[RowResult] =
    runConsumerSuite(
      watch,
      "watch_module",
      meterPath,
      "meter_module",
      {Order.low .. Order.high},
      checkDeliveryBound = false,
      deadlineMs = 120_000,
      checkLease = lease,
      leaseConfined = confined,
      leaseRemote = remote,
    )
      .filterIt(it.row.startsWith("lease["))

  proc allPass(rows: seq[RowResult], cases: openArray[string]) =
    ## Each case once per order; `retry` under `endWithin` only.
    for r in rows:
      if r.status != rsPass:
        echo r.row, " [", r.status, "]: ", r.detail
    for c in cases:
      let orders = (if c == "retry": 1 else: 5)
      checkpoint c
      check rows.countIt(it.row.startsWith("lease[" & c & "][") and it.status == rsPass) ==
        orders
    check rows.allIt(it.status == rsPass)

  suite "lcn-conform: the route lease on Nim kits (ROUTE-LEASE R10) [IMPL]":
    test "[IMPL-DECISION G1400] [IMPL-DECISION G1413] a plain kit's lease passes every lease row":
      rowsOf(watchPath, lease = true).allPass(LeaseRows)

    test "[IMPL-DECISION G1404] a confined kit's lease passes every row on its module thread":
      rowsOf(confinedPath, confined = true).allPass(LeaseConfinedRows)

    test "[IMPL-DECISION G1403] [IMPL-DECISION G1409] a lease over a remote binding passes every row":
      rowsOf(watchPath, remote = true).allPass(LeaseRemoteRows)
