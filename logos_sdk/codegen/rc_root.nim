## rc_root.nim: written by `nimble regen` from the mirrored Runtime Control
## contract (INTERFACE §5.2). PROVISIONAL (spec 513c8faa). Do not edit.

#!fmt: off
const ExpectedRcSchemaRoot*: array[32, uint8] = [
  0x7C'u8, 0xEF'u8, 0x50'u8, 0x97'u8, 0xFE'u8, 0x2D'u8, 0xF5'u8, 0x34'u8, 0x02'u8, 0xF4'u8, 0xCC'u8, 0x77'u8, 0xD0'u8, 0x16'u8, 0x40'u8, 0x22'u8,
  0xA6'u8, 0x24'u8, 0x84'u8, 0xB4'u8, 0xED'u8, 0xCF'u8, 0x41'u8, 0x0E'u8, 0x25'u8, 0xF6'u8, 0x7E'u8, 0x93'u8, 0x6C'u8, 0x4D'u8, 0xF8'u8, 0x30'u8,
]
  ## Recomputed from `mirrors/RNT/9.3.runtime-control.cddl` and its supporting
  ## schemas; compared against `runtime_control->vtable->schema_root` in
  ## `_MODULE_init()` (`INTERFACE §5.2`, `IFC-0986`).
