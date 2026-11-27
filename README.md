# MacClassic

An initial Macintosh Classic emulator core in Swift, using the sibling `../M68K`
package for the processor. Macintosh-specific memory and machine code stays here.
This is a ROM-execution foundation, **not a booting Macintosh yet**.

## Build and test

Requires Swift 6 and the M68K checkout alongside this directory.

```sh
swift build
swift test
swift run MacClassicProbe 'ROM/1990-10 - A49F9914 - Mac Classic.rom' 100000
```

The probe accepts a ROM path and optional positive instruction limit. It prints
reset vectors, recent PCs on failure, registers, instruction count and CPU clocks.
Exit codes: 0 = budget exhausted or STOP; 1 = execution diagnostic; 2 = input/load
error. Exit 0 does not mean the guest booted. No ROM is bundled or tracked in Git.

## Implemented

- Shared `MC68000` execution and external machine reset.
- Fixed 4 MiB zero-initialized RAM, 512 KiB ROM, 24-bit address masking and
  big-endian byte/word/long access.
- Startup ROM overlay; low-memory writes expose RAM, reset restores overlay
  without clearing RAM. Normal ROM mapping is read-only.
- Explicit host errors for unimplemented addresses, rather than fake device data.
- `$F00000–$FFFFEF` is treated as absent hardware: reads return 0, writes are
  ignored. MAME's `macse_map` (used by `macclasc`) installs no device there and
  its map comment calls the range "Open bus???". Returning 0 is an assumption,
  not an electrical open-bus model. The autovector range `$FFFFF0–$FFFFFF` is
  still undecoded and reports an error.
- Eight synthetic tests independent of any copyrighted ROM.

The initial memory-map/overlay policy follows the executable `ram_w_se` and
`macse_map` implementation in MAME's `src/mame/apple/mac128.cpp` (reviewed
2026-11-27). That file also contains a comment describing a different overlay
trigger (normal ROM access); hardware-accurate overlay decoding still needs
validation. The current tests verify the implemented policy, not hardware parity.

## Verified on 2026-11-27

`swift test` passed all eight tests (debug and release). The supplied
524288-byte ROM has SHA-1 `ccd10904ddc0fb6a1d216b2e9effd5ec6cf5a83d`. The
probe loaded PC `0040002A` and SSP `A49F9914`. The ROM reads `$F80000`,
compares it with `$55AAAA55`, and takes the normal branch at `$401BF8`. After
15 instructions / 154 CPU clocks it halts at PC `00401C14` on a byte write of
`$18` to `00EFE7FE` (VIA range). This is an expected diagnostic for missing
hardware, not a successful boot.

## Next work

Implement the 6522 VIA (next access: write at `$EFE7FE`), then timers/interrupts,
RTC/ADB, SCC, SWIM floppy and SCSI support.
Video, audio, storage images, input, real-time pacing and a macOS window are not
implemented. Address-map mirrors and bus timing also require hardware validation.
Do not put any of these Macintosh devices in the shared M68K package.
