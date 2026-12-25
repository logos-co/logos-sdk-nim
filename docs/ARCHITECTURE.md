# `logos-sdk-nim` Architecture Guide

> **Audience:** module authors writing a Logos module in Nim, contributors to this SDK, and maintainers of `logos-core-nim` and `logosd-nim`, whose system modules are built with it.
>
> **Specification baseline:** logos-lips `draft/logos-core-module-specs` at `513c8faa` (the `logos-lips` flake input; `SpecRevision` comes from `logos-sdk-common`'s generated pins). Checked against `master` (`v0.3.0-rc`), which tracks `logos-sdk-common` `v0.2.0` (`2df183c9`).
>
> **Companion documents:** [MODULE-KIT.md](MODULE-KIT.md) (the author's guide, exercised by a test), [STORAGE-FETCH.md](STORAGE-FETCH.md) (the `lcn.storage_fetch` contract), and `logos-sdk-common`'s `docs/ARCHITECTURE.md` and `docs/ROUTE-LEASE.md`.

---

## Table of Contents

1. [Purpose, Scope & Position](#1-purpose-scope--position)
2. [Specification-to-Code Traceability](#2-specification-to-code-traceability)
3. [Source Layout](#3-source-layout)
4. [Build: Nimble & Nix](#4-build-nimble--nix)
5. [Code Generation (`lcn-gen`)](#5-code-generation-lcn-gen)
6. [The Module Author's View](#6-the-module-authors-view)
7. [Nim Specifics](#7-nim-specifics)
8. [Known Limits](#8-known-limits)
9. [Deep-Dive Documentation Index](#9-deep-dive-documentation-index)

---

## 1. Purpose, Scope & Position

### What This Repository Is

`logos-sdk-nim` (package `logos_sdk`) lets a module author write a Logos module in Nim. A module is a shared library that exports the module lifecycle symbols of INTERFACE §2.6; the SDK generates those exports and the code behind them from the module's CDDL contract. It has three parts:

- **The module kit** (`logos_sdk/kit`, `logos_sdk/confined`): the runtime behind the exported C entries (init, dispatch, response ownership, failures, configuration, publishing, destroy), in two modes: *plain*, where entries run on the caller's thread, and *confined*, where the instance lives on one module thread with a chronos dispatcher.
- **Consumer helpers:** `RouteSet` for opening and renewing routes, route leases that keep one usable, a typed Runtime Control client, `connectRemote`, and typed `invoke` / `prepareInvoke` / `subscribe` calls generated per contract.
- **`lcn-gen`:** the generator. It writes the kit, Nim types and deterministic-CBOR codecs, and typed call helpers; for the language-neutral commands (headers, descriptions, export lists, the callback lint) it delegates to `logos-sdk-common`.

### What It Is Not

- **Not the language-neutral base.** Deterministic CBOR, BLAKE3, cdCDDLe, commitments, the hash profile, INTERFACE acceptance, the C mapping, `lcn-common`, `spectrace` and the Nix and lint tooling are `logos-sdk-common`'s.
- **Not a Runtime.** The Runtime, Loader and Module Host are `logos-core-nim`'s. Core's own Capability Authority, Loader, Orchestrator and Package Manager are modules built with this kit.
- **Not chronos-bound by default.** A plain kit imports `logos_sdk/kit` alone and stays chronos-free; only confined kits pull in chronos.
- **`kitbuild` is for test suites only** and never builds a release library.

### Position Relative to `logos-sdk-common` and the Core

```mermaid
flowchart TB
  subgraph Common["logos-sdk-common (Nimble dependency + flake input, v0.1.11)"]
    BASE["CBOR, cdCDDLe, commitments, hash,\nINTERFACE accept/validate, ABI checks,\nwipe, thread entry, libvisibility"]
    NEUTRAL["describe, exports, logos-types,\nlogos-runtime, cddl, lint-callbacks"]
    HARN["stand-in Runtime, bypath, freshthread,\ntestroute, lcn-conform runner"]
    NIX["Nix lib, overlays, spec data"]
  end

  subgraph ThisRepo["logos-sdk-nim"]
    GEN["lcn-gen\n(kit, nim, nim-common, calls)"]
    KIT["module kit runtime\n(kitrt, confinedrt, callrt, consumert)"]
    ROUTES["RouteSet, rcclient, connectRemote"]
    KB["kitbuild + fixtures (tests only)"]
  end

  subgraph Module["A Nim module (shared library)"]
    GENOUT["generated/<module>_kit.nim,\n_types.nim, .exports/.map"]
    AUTHOR["author's impl.nim\n(initModule, handlers, export<Module>(T))"]
  end

  subgraph Core["logos-core-nim"]
    SYS["Capability Authority, Loader,\nOrchestrator, Package Manager\n(themselves lcn-gen kits)"]
    LOADER["Loader / logos-module-host\n(dlopen, _MODULE_init)"]
  end

  BASE --> GEN
  BASE --> KIT
  NEUTRAL --> GEN
  HARN --> KB
  NIX --> ThisRepo
  GEN --> GENOUT
  KIT --> GENOUT
  ROUTES --> AUTHOR
  AUTHOR --> GENOUT
  KIT --> SYS
  LOADER -->|"loads, hands Runtime bindings"| Module
```

| Dependent | How it uses `logos-sdk-nim` |
|---|---|
| `logos-core-nim` | Nimble `requires "https://github.com/logos-co/logos-sdk-nim >= 0.2.4 & < 0.3.0"`, locked at `0.2.12` (`ca32af69`); flake input. Its system modules import `logos_sdk/kit`; its flake re-exports `lcn-gen`; its tests use `kitbuild` and the fixtures. |
| `logosd-nim` | Same range and lock. Imports `logos_sdk/kit`, `kit/rcclient`, `kit/remote`, `codegen/kitrt` and `codegen/kitgen`. |
| Module repositories | `storage_module`, `delivery_module`, the blockchain module, the RLN modules and others pin this flake and run `lcn-gen kit --confined --async-api` in their builds, with a regeneration check. |
| `logos-sdk-rust` | Builds Nim kit fixtures (`meter_module`, `watch_module`) from this flake's sources for cross-language route checks. |

From `logos-sdk-common` it takes the CBOR and commitment code, pins, INTERFACE acceptance, the C mapping and reverse mapper, the ABI checks, the thread-entry and wipe primitives, `codegen/{nimrt,cmirror,common_types,describe,exports,hostgen,cblint}`, the Runtime Control types, and the test harnesses (the stand-in Runtime, by-path loading, `freshthread`, `testroute`, the `lcn-conform` runner). The contract `.cddl` files for the shared fixtures and `lcn_storage_fetch.cddl` live in `logos-sdk-common` too.

---

## 2. Specification-to-Code Traceability

All section headings below exist at `513c8faa`.

| Specification | Sections | Implementation |
|---|---|---|
| **INTERFACE** | §1.1, §1.4.1 sensitive payloads, §2.1–§2.5 C mapping, §2.6 lifecycle symbols, §2.7 / §2.7.1 / §2.7.2 memory, §2.8 concurrency, §2.9.1–§2.9.3 async, §3 (via `lcn-gen cddl`), §4.3–§4.5.1, §5.1–§5.2, App A.1, A.3–A.5 | `codegen/kitgen.nim`, `kitrt.nim`, `confinedrt.nim`, `callrt.nim`, `invokert.nim`, `consumert.nim`, `nimgen.nim`, `callsgen.nim`, `common_mirrors.nim` |
| **RUNTIME** | §2.2, §2.3 direct static binding, §7.3 events, §9.2–§9.3 Runtime Control, §13 / §13.3 static registration | `kit/routes.nim`, `kit/rcclient.nim`, `kit/remote.nim`, `kit/lease.nim`, `<module>StaticSymbols()` in every kit |
| **CONFIG** | §2 schema, §6 startup delivery, §8 live reconfiguration, §9 types | `--configuration` / `--live-reconfiguration` in `kitgen.nim`; `kitrt.nim` checks the configuration input and calls `applyConfiguration` |
| **COMMITMENT** | §9.1 contract extension | `--extends` |
| **LOADER** | §3 realization descriptors | the static symbol table |
| **SYSTEM BCP** | §5.5 | `tests/test_logos_names.nim` |

Conformance claims (`conformance/claims/`): 127 INTERFACE units, 7 CONFIG units (§6 and §8), 1 RUNTIME unit (§2.2). The rest of those ledgers is claimed by `logos-sdk-common` or the core.

---

## 3. Source Layout

| Path | Role |
|---|---|
| `logos_sdk.nim` | The author's entry point; re-exports `logos_sdk/kit`. |
| `lcn_gen.nim` | The `lcn-gen` CLI. |
| `logos_sdk/kit.nim` | Facade every generated kit imports (`kitrt`, `common_mirrors`, `common_types`); keeps the Runtime Control client out. |
| `logos_sdk/confined.nim` | Facade for `--confined` kits: the kit plus `confinedrt`, `confinedcalls`, `hostsignals` and chronos. |
| `logos_sdk/codegen/kitgen.nim` | Generates `<module>_kit.nim` and the export lists. |
| `logos_sdk/codegen/nimgen.nim` | Generates Nim types and deterministic-CBOR codecs. |
| `logos_sdk/codegen/callsgen.nim` | Generates `<stem>_calls.nim` and `<stem>_calls.h`. |
| `logos_sdk/codegen/kitrt.nim` | Runtime of the exported C entries: init, destroy, dispatch, free, apply, failures, `ModuleServices`. |
| `logos_sdk/codegen/confinedrt.nim`, `confinedcalls.nim`, `handover.nim` | Confined mode: module thread, publisher thread, job handoff, post gate, async provider API, `invokeAsync`, C-memory nodes crossing threads. |
| `logos_sdk/codegen/callrt.nim`, `invokert.nim`, `consumert.nim` | Typed `_CALL_` support and `CallArena`; the consumer's `routeCall`; wrapped route handles with `subscribe`, `prepareInvoke` and end reports. |
| `logos_sdk/codegen/common_mirrors.nim` | Generated C-layout mirrors of `logos_types.h`. |
| `logos_sdk/kit/routes.nim`, `rcclient.nim`, `remote.nim`, `remotereg.nim` | `RouteSet`; typed Runtime Control calls; `connectRemote` and its per-instance registry, which also starts and ends the leases' helper threads. |
| `logos_sdk/kit/leaseterm.nim` | A route lease's decisions as plain values, without I/O: what is left on two clocks, when a renewal is due, the pause, what an answer means. |
| `logos_sdk/kit/lease.nim`, `confinedlease.nim` | `RouteLease` for every kit, without chronos; the futures of a confined module over it. |
| `logos_sdk/contracts/generated/` | Committed `lcn_NS_storage_fetch_{types,calls}.nim` and `_calls.h`. |
| `logos_sdk/testing/` | `kitbuild` (builds kits as shared libraries for suites), `kitdirs`, `fixturegen` (shared with core), the `lcn.storage_fetch` harness, fixture implementations and their committed generated kits. |
| `tests/` | 22 suites, extra kit implementations with their CDDL and C harnesses, committed outputs, support code. |
| `tools/` | `regen_sdk.nim`, `check_installs.nim`, `lint/layers.toml`, `sanitizer/reports.sh`, `ci/windows.ps1`. |
| `nix/sdk.nix` | The flake body. |
| `conformance/` | spectrace claims, extracts and inspection items. |

The package has no `srcDir`: sources sit at the root, and it installs `logos_sdk/`, `logos_sdk.nim` and `lcn_gen.nim`, with `lcn_gen` installed as `lcn-gen`.

---

## 4. Build: Nimble & Nix

### Dependencies

`nim >= 2.2.14 & < 2.3.0`, `results 0.5.x`, `chronos >= 4.4.0 & < 4.5.0` (for confined kits only; confined mode uses no API newer than 4.4.0 and refuses to compile under `chronosStrictReentrancy`), and `logos-sdk-common >= 0.1.3 & < 0.2.0`. These are ranges, not exact pins, because a module repository resolves them against its own libraries' locks. `nimble.lock` fixes the versions (chronos 4.4.1, results 0.5.1, `logos_sdk_common` 0.1.11 and transitive packages); `nix/nimble-deps.json` adds the fixed-output hashes. In Nix builds the lock's `logos_sdk_common` is replaced by the flake input at the same revision. Nimble ≥ 0.26 is required, and `tools/check_installs.nim` runs before every build and test because Nimble 0.26.2 checks no lock checksums.

### Nimble Tasks

`test` (orc), `test_release` (orc with `-d:release`), `test_refc`, `test_asan`, `test_tsan`, `test_msan`, and `regen`. Every Nimble command uses `--useSystemNim`. Suites can be sharded with `LCN_SHARD=k/n`.

### Flake Outputs

Systems: `x86_64-linux`, `aarch64-linux`, `aarch64-darwin`.

| Output | Contents |
|---|---|
| `packages` | `nim`, `nph`, `spectrace`, `lcn-common`, `lcn-conform`, `lcn-gen` (`nim c -d:release lcn_gen.nim`); Android SDK and suite bundles where Android exists. |
| `apps` | `lcn-gen`, plus common's `update-nimble-deps`, `spectrace`, `lcn-common`, `lcn-conform`, `bump`, `overrides`; `test-android`, `test-ios`. |
| `checks` | Per suite and variant `<suite>-{orc,refc,orc-release}` and on Linux `-asan`, `-tsan`, `-msan` (MSan skips five dlopen suites on aarch64); the lints `nph`, `lint-ctor-try`, `lint-first-write`, `lint-callbacks`, `lint-packaging`, `lint-layers`, `lint-xpkg`; `no-test-hooks`, `spec-ledger`, `spec-owners`, `spec-gate`; `affected-suites`, `mobile-list`, `mobile-paths`. |
| `lib` | Common's `lib`, with `forSystem` extended by `lcnGen`. There is no dedicated module-builder function: module flakes combine `lib.forSystem` and `packages.lcn-gen` themselves. |
| `legacyPackages`, `devShells`, `formatter`, `overlays` | CI shards from common's `ciLayout`; a development shell; nph; the Nim overlay. |

### Building a Module

From [MODULE-KIT.md](MODULE-KIT.md) §2 and §8 (Linux; `--mm:orc` works as well as `--mm:refc`):

```sh
lcn-gen kit --confined --async-api --out:generated counter_module.cddl
nim c --app:lib --mm:refc -d:noSignalHandler --import:logos_sdk_common/base/hostsignals \
  --nimMainPrefix:libcounter --passL:-Wl,--version-script=generated/counter_module_kit.map \
  -o:libcounter_module.so counter_impl.nim
```

On macOS the export list is passed with `-exported_symbols_list` and the library gets `-install_name @rpath/…`; on Windows there is no export list, and a library exports only what it marks. Each library's Nim runtime starts in a load-time constructor, apart from the host's and other modules'. Module repositories run the same `lcn-gen` invocation in their flakes and check that the committed output is current.

### CI

`.github/workflows/ci.yml`: a `nix` job over Linux x86_64, Linux arm64 and macOS crossed with the groups `orc-spec`, `refc`, `orc-release` and, on Linux, `asan`, `tsan`, `msan` (sanitizer legs do not block unless `SANITIZERS_BLOCKING` is set); a `nimble` job (`test`, `test_refc` on Linux and macOS inside `nix develop`); and a `windows` job (Nim 2.2.14 and MinGW pinned by SHA-256).

---

## 5. Code Generation (`lcn-gen`)

### Commands

| Command | Output |
|---|---|
| `kit` | `<module>_types.nim`, optionally `<module>_configuration_types.nim`, `<module>_kit.nim`, `<module>_kit.exports` (ld64) and `<module>_kit.map` (GNU version script). Flags: `--confined`, `--async-api` (needs `--confined`), `--encoded-response:METHOD` (needs both), `--configuration FILE --configuration-root NAME [--live-reconfiguration]`, `--extends`, `--interface`, `--supporting`. |
| `nim` | Nim types and codecs for a contract set. |
| `nim-common` | The common schema's Nim types (`logos-sdk-common`'s `codegen/common_types.nim` and `contracts/rc_types.nim` are written by this). |
| `calls` | `<stem>_types.h`, `<stem>_types.nim`, `<stem>_calls.nim`, `<stem>_calls.h`: typed consumer calls. |
| `logos-types`, `logos-runtime`, `types`, `cddl`, `describe`, `exports`, `lint-callbacks` | The language-neutral commands, delegated to `logos-sdk-common`. |

The inputs are CDDL documents: the module's primary document (with `_module`), interface documents (`_interface`) and supporting schemas, accepted by `logos-sdk-common`'s `acceptContractSet` / `acceptBinding`. `--module:NAME` without a primary document makes an interface-only provider, or, with no `--interface` either, a lifecycle-only module. A binding description (`.lcnbd`) is an output of `describe`, not an input to `kit`.

### What a Kit Contains

`<module>_kit.nim` holds the embedded contract documents and the call-surface descriptor bytes (INTERFACE §2.6), a per-thread validator, `publish` / `publishScoped` per event, the dispatch route, C-layout mirrors and converters for the typed `_CALL_` functions, and the template `export<Module>(T)` that defines the exported symbols, including `<module>StaticSymbols()` for static registration (RUNTIME §13.3). Confined kits add `publishAsync` and invocation-scoped publishing and end by restoring host signal handlers.

`nimgen` names types by the PascalCase of the C stem (`storage.space_info` → `StorageSpaceInfo`), uses `Opt` for optional fields and `ref` on recursive edges, and writes `enc<Name>` / `dec<Name>` codecs whose decoders accept only checked values. C names that collide under Nim's identifier rules are refused.

### Symbols and Pins

Exported symbols are `logos_<module>_MODULE_<suffix>` and `logos_<module>_CALL_<namespace>_<Method>`; helpers start with `lcn_`, never `logos_`. The descriptor bytes come from `logos-sdk-common`'s `callSurfaceDescriptor` and embed the commitment model, hash profile, hash suite and schema root from its pins; configuration roots are computed at generation. Nothing is hand-typed.

### Regeneration

`nimble regen` (`tools/regen_sdk.nim`) rewrites every committed output. A test fails when any committed file, or `logos-sdk-common`'s committed `common_types.nim` and `rc_types.nim`, differs from what `lcn-gen` writes now, or lacks the "PROVISIONAL (spec 513c8faa)" stamp. Generated files opt out of nph, and `.gitattributes` forces LF because outputs compare byte for byte. `kit` writes its files one by one; `cddl`, `describe` and `exports` write all or nothing.

---

## 6. The Module Author's View

### A Minimal Module

The smallest provider in the fixtures (`logos_sdk/testing/fixtures/beacon_impl.nim`) declares one event and no method:

```nim
import ../generated/beacon_module_kit

type Beacon* = ref object
  services*: ModuleServices

proc initModule(_: type Beacon, init: ModuleInit): Result[Beacon, InvocationFailure] =
  ok(Beacon(services: init.services))

exportBeaconModule(Beacon)
```

A module with a method adds one handler per method, found by overload resolution on the bare method name (from [MODULE-KIT.md](MODULE-KIT.md) §1):

```nim
proc increment(
    m: Counter, request: CounterIncrementRequest
): Result[CounterIncrementResponse, InvocationFailure] =
  if request.amount == 0:
    return err(failure(ecInvalidParams, "amount must not be 0"))
  let total = m.totals.getOrDefault(request.key) + request.amount
  m.totals[request.key] = total
  discard m.services.publish(CounterChangedEvent(key: request.key, total: total))
  ok(CounterIncrementResponse(total: total))
```

In a confined kit a handler may instead take an `Invocation` and return a `Future`, declared `{.async: (raises: []).}`. Optional procs are `destroyModule(T)` and, with live configuration, `applyConfiguration(T, <Root>)`; with configuration, `initModule` also takes the decoded configuration root.

### Exported Symbols

| Symbol | When |
|---|---|
| `_MODULE_name`, `_MODULE_init`, `_MODULE_destroy` | Always (a lifecycle-only kit exports these three). |
| `_MODULE_call_surface`, `_MODULE_dispatch`, `_MODULE_free` | Providers. |
| `_MODULE_apply_configuration` | `--live-reconfiguration`. |
| `_MODULE_async_api` | `--confined --async-api`. |
| `_CALL_<namespace>_<Method>` | One per method: the typed provider functions. |

Each is `exportc`, `dynlib`, `cdecl`, `gcsafe`, `raises: []`. Entries that touch the Nim heap start with `kitEnter()`; `_name`, `_call_surface` and `_async_api` touch none. The export lists hide everything else, `NimMain` included.

### Lifecycle

```mermaid
sequenceDiagram
  autonumber
  participant RT as Runtime / Module Host
  participant K as Kit (generated + kitrt)
  participant M as Author code (T)

  RT->>K: _MODULE_init(input)
  K->>K: checkInitInput (ABI version 3, extent, bindings), copy input, check configuration
  K->>M: initModule(T, ModuleInit[, config])
  M-->>K: ok(instance) / err(failure)
  K-->>RT: context (instance kept behind a C-allocated context) or error code
  RT->>K: _MODULE_dispatch(method, request CBOR)
  K->>K: validate request against the schema
  K->>M: handler(instance, typed request)
  M-->>K: ok(response) / err(failure)
  K->>K: check response, copy into a C buffer
  K-->>RT: response buffer (freed later by _MODULE_free)
  RT->>K: _MODULE_destroy(context)
  K->>M: destroyModule(instance) [optional]
  K->>K: release remote bindings, free context
```

- **Init** checks the init input, copies it into `ModuleInit` (`services`, `stateDir`, `configuration`, `configurationRevision`), and checks configuration bytes against the embedded configuration-schema commitment before author code runs. An unconfigured kit refuses a configuration. On failure the kit releases remote bindings and returns a nonzero code with a null context.
- **Dispatch** validates the request before the handler and checks the response before it leaves; an unknown method answers `METHOD_NOT_FOUND`.
- **Events:** `publish(services, event)` and `publishScoped(…)`. A plain kit calls the Runtime's publish callback at once. A confined kit queues to a publisher thread (64 events or 1 MiB), so `OK` means queued; `publishAsync` waits for the Runtime's answer.
- **Calling other modules:** `newRouteSet(services)`, `openRoute`, `renewRoute`, `closeRoute`, `materialize`, `prepareRc`, Runtime Control subscriptions; the typed `invoke`, `prepareInvoke` and `subscribe` from `<stem>_calls.nim`; `invokeAsync` in confined mode; `connectRemote` for another Runtime. Routes are established through Runtime Control (`establish_route`, RUNTIME §9.3); calls then go over the materialized route handle.
- **Keeping a route:** `newLease(set, root, schema, …)` gives a `RouteLease` that stands where a route handle stands: `invoke`, `prepareInvoke`, `subscribe`; `invokeAsync`, `keepRenewed`, `closeAsync` and `releaseAsync` in confined mode. It follows `logos-sdk-common`'s ROUTE-LEASE.md (R1–R12).
- **Caller and cancellation:** `services.caller()`, `services.isCancelled()`, and in async handlers `inv.caller()`, `inv.isCancelled()`.
- **Destroy:** a plain kit runs `destroyModule`, drops its reference, ends the remote registry and frees the context. A confined kit runs `destroyModule` on the module thread (it may be async), drains the publisher, answers remaining jobs `NOT_READY`, and joins both threads before returning.

### Confined Mode

`--confined` gives each context one module thread running a chronos dispatcher, plus a publisher thread. The instance is created, used and released only on the module thread. Each entry builds a job on the caller's stack, queues it under a lock, wakes the module thread and waits; a re-entrant call from the module thread runs inline. Foreign threads hand work to the module thread with `services.poster` and `post`, and C code can call the exported `lcn_kit_post(poster, fn, payload)`; a slot-and-generation gate refuses posts after free. Events queued for the module thread's handlers are bounded at 1,024. With `--async-api` the kit exports the deferred provider API (INTERFACE §2.9.2): `submit` queues the call and returns, and `request_cancel` cancels the handler's future. `--encoded-response:METHOD` lets a handler return pre-encoded bytes, refused for a marked response.

---

## 7. Nim Specifics

### Memory and Ownership

- **Memory managers:** suites run under orc, refc and orc with `-d:release` (`kitbuild` also accepts arc). In a plain kit under refc, handlers that run on other threads must not store GC'd values in the instance; a refc module whose handlers keep GC'd state must be confined.
- **Across the C ABI:** the module context is C-allocated, because destroy may run on another thread. A dispatch response is copied into a C block with a 16-byte length header, and `_MODULE_free` zeroes and frees it from any thread. Typed `_CALL_` responses live in one `CallArena` of chained, C-allocated blocks that becomes the `logos_response_owner_t` (INTERFACE §2.7.1); on failure the arena is released and outputs are untouched. On the consumer side, `routeCall` decodes a success buffer into Nim-owned values and calls the route's `release_response` exactly once.
- **Confined handoff:** no GC'd value crosses threads; the module thread writes the outcome into the job's fixed storage, and queued items live in C memory, zeroed after last use.
- **Sensitive payloads** (INTERFACE §1.4.1): a marked request is validated in a marked scope; marked trees and typed values are wiped; every dispatch response buffer and failure copy is zeroed on release, marked or not; `prepareInvoke` erases a marked decoded response once its callback returns. Wiping uses explicit `secureZero` calls, not destructors, and a free-scan audit build tests it. It is the Runtime and Module Host, not the kit, that refuse marked contracts when built with refc.

### Errors

Every runtime module and generated kit is `{.push raises: [], gcsafe.}`, and handlers must raise nothing, so exceptions are excluded at compile time rather than caught at the boundary. Failures are values: `failure(code, msg)` and `moduleError(msg)` over the `logos.error_code` registry (`OK` 0 through `CANCELLED` 9). A handler may return `METHOD_NOT_FOUND`, `INVALID_PARAMS`, `MODULE_ERROR` or `CANCELLED`; a code that is not a valid status becomes `MODULE_ERROR` without diagnostics. The failure message (clipped to 512 bytes) and detail (≤ 4,096 bytes) live in thread-local storage until the next kit call on that thread. A fatal path in the confined runtime writes one fixed line and aborts without allocating.

### Threading and Async

- **Plain kit:** any entry may run on any thread, concurrently on one context; `kitEnter` registers the thread with the library's Nim runtime, and read-only tables are per thread (INTERFACE §2.8).
- **Callbacks** handed to the Runtime carry `{.lcnCallback.}` (registration first) or `{.lcnModuleThread.}` for posted procs, or a stated exemption; `lint-callbacks` checks this. Consumer callbacks run on whatever thread the binding uses, or, with a confined dispatcher, on the module thread in arrival order.
- **Confined kit:** chronos's dispatcher on the module thread belongs to the kit; the author must never close or replace it, and must never block that thread (a synchronous `invoke` or Runtime Control call there can deadlock).

- **Route leases:** a `RouteLease` is one block of C memory with a lock, a reference count and `nimcall` callbacks, so any thread may use it under orc and refc, and a use after its set's close is refused, not undefined. One renewal or open runs at a time. A use that may block runs it on its own thread; on a module thread it is a prepared Runtime Control call, and `materialize_route`, which has no asynchronous form, runs on a helper thread that the instance knows and its stop waits for. No callback runs under a lock of the kit. In a plain kit a carried subscription copies the events that arrive while it moves, or while its handler runs, and delivers them next, in order.

### FFI, ABI and Loading

The C headers come from `logos-sdk-common` (`logos_types.h`, `logos_runtime.h`); `lcn-gen types|calls` writes the contract-specific `_types.h` and `_calls.h`. ABI version checks are common's (`ModuleInit`, route vtable and Runtime Control vtable version 3; async call, async provider and invocation context version 1). Libraries are built with `-d:noSignalHandler`, hidden C visibility and their own `--nimMainPrefix`, so a module's Nim runtime never meets the host's or another module's.

### Mobile

Every kit defines `<module>StaticSymbols()`, and a test checks it names the same symbols as `lcn-common static-table`, so `direct_static` hosts on Android and iOS can register modules without `dlopen`. `tests/mobile.list` runs 15 suites on Android and iOS and skips 7 that need host-built libraries or host tools; Android runs on the x86_64 emulator (arm64 is built only) and iOS on the simulator on Apple silicon. `mobile-audit` is `logos-sdk-common`'s tool.

### Testing

22 suites: the in-process ABI (`test_kit`), confined mode, `dlopen` with foreign threads, typed calls, consumer handles, the foreign-thread rule, remote bindings, route leases (plain values, plain, confined and remote, each against a mock Runtime in shared memory), wiping, regeneration and codecs, description round trips, the `lcn-conform` runner over Nim kits, its lease rows too, common's stand-in and by-path harnesses over Nim kits, the `lcn.storage_fetch` contract, static tables, `logos_` names, and the author's guide (whose code blocks run verbatim). `kitbuild` builds each variant into its own directory with its own nimcache, locks concurrent builds, and turns strict destroy on by default.

---

## 8. Known Limits

- Kit output is **PROVISIONAL** until the spec owner settles INTERFACE App A.3 and A.4.
- **Route lease:** on a module thread the first `lease.handle()` always answers `NOT_READY`; a deadline longer than the route's validity is never met; a blocking call inside a handler of the lease's own route costs a renewal and a new handle each time; at a new handle the same event may come twice, and nothing is replayed. In a plain kit up to 1,024 events wait for a slow handler after a move; past that the delivering thread waits, as in the handler itself, but not while the handler is in a blocking call.
- Confined mode: publisher queue 64 events / 1 MiB, delivery bound 1,024, destroy waits up to 2 s for cancelled handlers. Events and end reports are not delivered once destroy begins, and posts queued at destroy end are dropped. Inside a handler, operations on the same handle answer `NOT_READY`.
- `openRoute` does not follow continuations through a `connect_remote` binding.
- macOS rebuilds are not byte-reproducible: publish one canonical build.
- A `CborValue` must not contain itself (it leaks under orc and refc).
- Missing thread registration is only reliably detected under orc without `useMalloc`.
- C consumers get typed invoke and clear helpers, but no typed subscribe helper.
- `lcn.storage_fetch`'s read length bound (1 byte to 1 MiB) is not expressible in the schema.
- Nimble 0.26.2 checks no lock checksums, hence `check_installs`.

### Documentation Drift Noticed While Writing This Guide

These disagree with the code and are left for a separate change:

- [MODULE-KIT.md](MODULE-KIT.md) allows Nim 2.2.12 or later for orc libraries; the Nimble file requires 2.2.14. Its §9 (packaging) predates the repository split: version `0.1.0`, a `logos_sdk` requirement without a URL, and install paths under `SDK_COPY/sdk`. It names `kit-toolchains-*` checks that are core's, `lcn-gen lint-callbacks` where the check runs `lcn-common lint-callbacks`, and `logos_sdk/...` paths for modules now in `logos_sdk_common/` (`cbor`, `testing/freshthread`, `testing/lockcheck`).
- [STORAGE-FETCH.md](STORAGE-FETCH.md) places `lcn_storage_fetch.cddl`, its root and the fake fixture under `logos_sdk/`; they are in `logos-sdk-common`. Its `tests/test_storage_fetch.nim` is core's.
- Comments in tests, `testing/config.nims`, `tools/check_installs.nim`, `kitbuild.nim`, `tools/sanitizer/reports.sh` and `lcn_gen.nim` still name `logos_sdk/...`, `logos_core.nimble` or `src/` paths from before the split.
- The generated confined kit header says entries "may run on any thread, concurrently", then that every entry using the instance runs on the module thread.

---

## 9. Deep-Dive Documentation Index

| Document | Topic |
|---|---|
| [MODULE-KIT.md](MODULE-KIT.md) | The author's guide: a full confined example, generation, handlers, failures, configuration, publishing, calling other modules, wiping, building, packaging, foreign threads. |
| [STORAGE-FETCH.md](STORAGE-FETCH.md) | The `lcn.storage_fetch` contract that storage providers implement and the Package Manager uses. |
| `logos-sdk-common`'s `docs/ARCHITECTURE.md` | The language-neutral base this SDK builds on. |
| `logos-sdk-common`'s `docs/ROUTE-LEASE.md` | Route-lease rules R1–R12. |
| `logos-core-nim`'s `docs/ARCHITECTURE.md` | The Runtime that loads these modules. |
