# Experimental 800×600 and 1024×768 monochrome desktops

The default remains 512×342. Opt in to a larger guest desktop (not just host
window magnification):

```sh
swift run -c release MacClassicProbe \
  'ROM/1990-10 - A49F9914 - Mac Classic.rom' 9223372036854775807 \
  --disk IMG/macos755-classic-v3-scsi.img --display --resolution 1024x768
```

Use `--resolution 800x600` for the smaller experimental desktop.
Use `--resolution 512x342` or omit the option for the original display.
Click the display to capture input; Escape releases it. Earlier disk images displayed
Apple Photo Access and QuickTime compatibility warnings during startup; Return
dismisses each. These also occurred in the default mode.

## Implementation and limits

- Only the unmodified A49F9914 Classic ROM is accepted for experimental mode.
  SHA-256: `c1c47260bacac2473e21849925fbfdf48e5ab584aaef7c6d54569d0cb6b41cce`.
- Patches affect an in-memory copy, never the ROM file. `--disk` remains
  read-only; `--writable-disk` modifies an explicitly selected working copy
  (see README for copying, persistence and shutdown precautions).
  No Macintosh-specific changes belong in shared M68K.
- Both experimental bitmaps are one bit per pixel: 800×600 uses 100 bytes per row
  and 60,000 visible bytes; 1024×768 uses 128 bytes per row and 98,304 visible bytes.
  A 256 KiB video aperture begins at `$540000`. The extra space permits ROM
  drawing accesses past the visible end.
- A ten-byte read-only setup routine at `$530000` sets low-memory `ScrnBase`.
  Two twelve-byte cursor helpers follow it, making 34 mapped bytes in total.
  The 1024×768 patches call these helpers to load a positive 128-byte stride
  using `MOVE.L`, rather than the sign-extending `MOVEQ` used by smaller modes.
  The helpers preserve the displaced instructions and return to the original ROM.
  This does not replace the floppy driver or overwrite unused-looking ROM bytes.
- Raster and audio timing retain the existing 352 clocks/line and 370 lines/frame.
  This is an experimental display extension, not original Classic hardware.
- Fixed-resolution software and direct accesses to the original RAM framebuffer
  are not guaranteed to work. No color mode is provided.

ROM patch locations were checked against Mini vMac's Classic branch in
`src/SCRNHACK.h` (lines 262–361) and the checksum patch in `src/ROMEMDEV.c`
(lines 274–275), from `minivmac/minivmac` on GitHub. The mapped setup routine
is separate from Mini vMac's replacement-floppy-driver patch storage.

## Verification

Release build and all 97 release tests passed with the local ROM tests enabled.
Tests in `Tests/MacClassicCoreTests/ExperimentalVideoTests.swift` cover geometry,
unsupported/modified ROM rejection, patched constants, read-only setup code,
byte/word/long video accesses, 24-bit masking, visible corners, aperture lookahead,
overlay/reset/bank isolation, and audio/raster clock relationships in all three modes.
The 1024×768 tests execute both cursor helpers through the shared MC68000, checking
return PCs/stacks, positive 128-byte row advancement, and the last-row offset.

```sh
MACCLASSIC_TEST_ROM="$PWD/ROM/1990-10 - A49F9914 - Mac Classic.rom" swift test -c release
```

Without the environment variable, ROM-dependent tests are explicitly skipped;
synthetic tests still run. ROM data is not embedded in tests.

Earlier, a local headless harness booted the original read-only SCSI image in
default and 800×600 modes,
dismissed the two startup warnings through ADB Return events, and captured Finder
menu/desktop text. Injected ADB motion reached all four corners: `(0,0)`,
`(799,0)`, `(799,599)`, `(0,599)` in larger mode, and the corresponding
`511×341` limits in default mode, without an execution diagnostic. PNG dimensions
were independently checked as 800×600 and 512×342.

The 1024×768 harness run used `IMG/macos755-classic-v3-scsi.img` and completed
234 million guest instructions without an execution diagnostic. OCR captured
Finder's File/Edit/View/Label/Special menu text. Injected ADB motion reached
`(0,0)`, `(1023,0)`, `(1023,767)`, and `(0,767)`; `ScrnBase` stayed `$540000`.
Finder and bottom-right snapshots were independently checked as 1024×768.
The on-disk ROM SHA-256 still matched the value above after the run.

Window dragging/scrolling, visual cursor restoration at every edge, live host
input scaling, and listening to audio in the larger modes still need interactive
acceptance testing. Headless execution and cursor-coordinate checks do not prove
those behaviors or broad application compatibility.
