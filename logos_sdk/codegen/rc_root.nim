## rc_root.nim: written by `nimble regen` from the mirrored Runtime Control
## contract (INTERFACE §5.2). PROVISIONAL (spec 91b1e4cd). Do not edit.

#!fmt: off
const ExpectedRcSchemaRoot*: array[32, uint8] = [
  0x75'u8, 0xF8'u8, 0x63'u8, 0xB6'u8, 0x4A'u8, 0x7A'u8, 0x1F'u8, 0xF9'u8, 0x21'u8, 0x8A'u8, 0xAD'u8, 0x50'u8, 0xD0'u8, 0x5E'u8, 0x13'u8, 0xAB'u8,
  0xCD'u8, 0x3C'u8, 0x34'u8, 0x5F'u8, 0x00'u8, 0x33'u8, 0x48'u8, 0x0F'u8, 0xAA'u8, 0x56'u8, 0x0C'u8, 0x21'u8, 0xE6'u8, 0xC3'u8, 0x80'u8, 0x58'u8,
]
  ## Recomputed from `mirrors/RNT/9.3.runtime-control.cddl` and its supporting
  ## schemas; compared against `runtime_control->vtable->schema_root` in
  ## `_MODULE_init()` (`INTERFACE §5.2`, `IFC-0986`).
