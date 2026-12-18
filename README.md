# logos-sdk-nim

> [!WARNING]
> **Provisional Spec Overlay (`D32` — `shared-module-host`):** `master` (`v0.3.0-rc`) builds on `logos-sdk-common` with published specs at `6cac8335` plus `spec/overlay/shared-module-host.patch` (proposed amendment `logos-lips` `98328ef0`, awaiting spec-owner acceptance). Builds from `master` do **not** conform to the published `6cac8335` contracts until the amendment is accepted. Conformant `6cac8335` releases live on `release/v0.2.x`.

Layer 1 (Nim) of the Logos Core implementation: the Nim module kit (`logos_sdk/kit` and `logos_sdk/confined`), typed call helpers (`callsgen`), Nim type/codec emitters (`nimgen`), and `lcn-gen`.

The language-neutral Logos Core base (deterministic CBOR, BLAKE3, cdCDDLe, hash profile, commitment model, INTERFACE acceptance & C mapping, `lcn-common`, `spectrace`, and shared Nix/lint tooling) lives in `logos-sdk-common`.

## Building and testing

### With Nix

```bash
nix flake check
nix run .#lcn-gen -- --help
nix run .#spectrace -- --help
```

### With Nimble

Every Nimble command passes `--useSystemNim` so Nimble uses the pinned Nim compiler on `PATH` and never writes a `nim` entry into `nimble.lock`:

```bash
nimble --useSystemNim setup -l
nimble --useSystemNim test
nimble --useSystemNim test_refc
nimble --useSystemNim test_release
```

On macOS, sanitizers run through the Xcode toolchain:

```bash
nimble --useSystemNim test_asan
nimble --useSystemNim test_tsan
```

To regenerate committed `lcn-gen` outputs:

```bash
nimble --useSystemNim regen
```

## Relocking dependents

When a new SDK commit is ready, relock sibling dependent checkouts (`logos-core-nim`, module repositories) offline with:

```bash
nix run .#bump -- /path/to/logos-sdk-nim
```

## Documentation

- [docs/MODULE-KIT.md](docs/MODULE-KIT.md) — writing Nim modules with `lcn-gen kit` and `lcn-gen calls`.
- [logos-sdk-common](https://github.com/logos-co/logos-sdk-common) — the C ABI headers and their generators.
- [logos-core-nim's docs/CONFORMANCE.md](https://github.com/logos-co/logos-core-nim/blob/master/docs/CONFORMANCE.md) — conformance claims and verification, this repository's (`conformance/`) included.
