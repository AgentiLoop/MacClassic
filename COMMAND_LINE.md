# Classic command line

The `Classic` executable runs either a **Macintosh Classic** (MC68000, the default)
or an experimental **Quadra 700** (MC68040), headless or in a window. Both CPU
cores come from [M68K](https://github.com/AgentiLoop/M68K) 1.1.0 or later.

```sh
swift build -c release
.build/release/Classic <ROM path> [instruction limit] [options]
# or: swift run -c release Classic <ROM path> [instruction limit] [options]
```

ROMs and disk images are not included; supply your own.

## Arguments

| Argument | Meaning |
|---|---|
| `<ROM path>` | Required. A 512 KiB Macintosh Classic ROM, or a 1 MiB Quadra 700 ROM with `--machine quadra700`. |
| `[instruction limit]` | Optional number of instructions to run. Default 100,000, except Quadra `--display`, which defaults to `0`. `0` means unlimited and is accepted only for the Quadra; for a long Classic session use a large number such as `9223372036854775807`. |

## Options

| Option | Classic | Quadra 700 | Meaning |
|---|---|---|---|
| `--machine classic\|quadra700` | default | ✓ | Which machine to emulate. |
| `--display` | ✓ | ✓ | Open a window with keyboard, mouse and sound. Without it the run is headless and prints registers at the end. |
| `--disk <image>` | ✓ | ✓ | Attach a disk image read-only as SCSI ID 0. |
| `--writable-disk <image>` | ✓ | ✓ | Attach a disk image read/write as SCSI ID 0. The file is changed in place; use a copy. Cannot be combined with `--disk`. |
| `--resolution <WxH>` | `512x342` (default), `800x600`, `1024x768` | `640x480` (default), `1024x768` | Screen size. Non-default sizes patch an in-memory copy of the ROM and require the exact supported ROM. |
| `--thousands` / `--millions` | — | with `--resolution 1024x768` | Deepest colour mode offered at 1024×768 (default `--millions`). Only one can be given. |
| `--turbo` | — | with `--display` | Start unthrottled: as many instructions a second as the host manages, instead of the emulated 19.6 million. Guest clocks and timers run fast and sound is muted while it is on. **Machine > Turbo** (Control-Command-T) switches it at any time. |
| `--snapshot <file.png>` | ✓ | ✓ | Save the screen as a PNG when the run ends (instruction limit, halt or STOP). Closing the window does not save one. |

Unknown options, missing values and invalid combinations print an error and exit
with status 2. Running with no arguments prints the usage line.

## Macintosh Classic mode

Emulates a Macintosh Classic: 68000 at 7.8336 MHz with cycle counts, 4 MiB RAM,
512×342 monochrome screen, VIA, SCSI (NCR 5380), ADB keyboard and mouse,
RTC/PRAM and sound. The window runs one emulated frame per host frame.

```sh
# Boot to the desktop in a window (read-only disk)
.build/release/Classic 'ROM/1990-10 - A49F9914 - Mac Classic.rom' 9223372036854775807 \
    --disk IMG/macos755-classic-v3-scsi.img --display

# Larger experimental monochrome desktop
.build/release/Classic 'ROM/1990-10 - A49F9914 - Mac Classic.rom' 9223372036854775807 \
    --disk IMG/macos755-classic-v3-scsi.img --display --resolution 1024x768

# Writable working copy (shut down inside Mac OS before quitting)
cp -n IMG/macos755-classic-v3-scsi.img IMG/macos755-classic-writable.img
.build/release/Classic 'ROM/1990-10 - A49F9914 - Mac Classic.rom' 9223372036854775807 \
    --writable-disk IMG/macos755-classic-writable.img --display

# Headless: 160 million instructions, then save the screen
.build/release/Classic 'ROM/1990-10 - A49F9914 - Mac Classic.rom' 160000000 \
    --disk IMG/macos755-classic-v3-scsi.img --snapshot /tmp/classic.png
```

`800x600` and `1024x768` require the A49F9914 ROM; software that assumes the
fixed 512×342 screen may not work with them. See `EXPERIMENTAL_VIDEO.md`.

## Quadra 700 mode (experimental)

Emulates a Quadra 700: MC68040 (untimed, about 19.6 million instructions per
emulated second), 36 MiB RAM (32-bit addressing on at every launch), DAFB colour video, two VIAs, NCR 53C96 SCSI, EASC
stereo sound, ADB, SCC, SWIM (no drives) and SONIC registers. In `--display`
mode the CPU runs on its own thread, paced to real time. Mac OS 7.5.5 boots to
the Finder, but compatibility is incomplete.

```sh
# Run in a window until you quit (limit defaults to 0 = unlimited with --display)
.build/release/Classic 'ROM/1991-10 - 420DBFF3 - Quadra 700&900 & PB140&170.ROM' \
    --machine quadra700 --disk IMG/macos755-quadra700.img --display

# Experimental 1024x768 with thousands of colours as the deepest mode
.build/release/Classic 'ROM/1991-10 - 420DBFF3 - Quadra 700&900 & PB140&170.ROM' 0 \
    --machine quadra700 --disk IMG/macos755-quadra700.img --display \
    --resolution 1024x768 --thousands

# Headless benchmark/diagnostic: 150 million instructions, then save the screen
.build/release/Classic 'ROM/1991-10 - 420DBFF3 - Quadra 700&900 & PB140&170.ROM' 150000000 \
    --machine quadra700 --disk IMG/macos755-quadra700.img --snapshot /tmp/quadra.png
```

`1024x768` patches an in-memory copy of the 420DBFF3 ROM and gives the DAFB 4 MB
of VRAM; it is not a stock Quadra monitor mode. Disk images need an Apple
partition map with a 68000 driver; `Tools/prepare_scsi_disk.py` builds one.

## In the window

- Click the screen to capture the mouse; that click is not sent to the Mac.
- **Escape** releases the mouse. Switching away from the window releases it too.
- **Command-Q** quits the emulator; other Command combinations go to the Mac.
- When execution stops, the last frame stays on screen and the title bar shows why.

## Display rendering

Both live windows use Metal when available, with CPU presentation as a fallback if
Metal initialization fails. The startup log identifies the selected renderer.
Guest pixels remain packed until the GPU decodes them: Classic monochrome and
Quadra 1/2/4/8-bit indexed, x555, and xRGB modes use the same presentation path.
PNG snapshots still use the CPU reference renderer.

Quadra snapshots capture pixels, palette, stride and dimensions together at an
emulated frame boundary. Disabled video clears to black. Three upload buffers
are reused only after GPU completion; unchanged frames skip rendering. This
addresses host-side stale frames and upload races, not incomplete drawing inside
guest QuickDraw. No QuickDraw traps or guest instruction/cycle counts are changed.

Validation on Apple M4: 131 release tests passed, including GPU readback equality
against the CPU renderer at all six depths, palette changes, disabled display,
VRAM bounds, orientation/scaling and three simultaneous uploads. Both live windows
logged Metal initialization and reached their smoke-test instruction limits.
Interactive Finder drawing and guest-controlled mode switches have not yet been
visually verified; CPU fallback and non-Apple GPUs have not been exercised.

Run the diagnostic with `swift test -c release --filter packedScanoutPreparationTimings`.
One isolated 120-iteration run measured:

| Operation | CPU reference | New host preparation/submission | GPU |
|---|---:|---:|---:|
| Classic 512×342 snapshot | 308.5 µs grayscale expansion | 0.50 µs packed snapshot only | not measured |
| Quadra 640×480 1-bit | 430.6 µs RGBA conversion | 29.0 µs | 33.9 µs |
| Quadra 640×480 8-bit | 431.3 µs RGBA conversion | 24.5 µs | 33.7 µs |
| Quadra 640×480 32-bit | 581.6 µs RGBA conversion | 55.9 µs | 27.8 µs |

These are rendering microbenchmarks, not whole-emulator speedups or guest cycle
savings. The old 32-bit live path already bypassed RGBA conversion, so its table
entry is a reference-decoder comparison, not an old-versus-new live-path result.

## Exit status (headless)

| Status | Meaning |
|---|---|
| 0 | Instruction limit reached or CPU stopped. This does not mean the Mac booted. |
| 1 | Execution halted with a diagnostic (registers and recent PCs are printed). |
| 2 | Bad arguments, or the ROM, disk image or snapshot could not be loaded/saved. |

In `--display` mode the status is 0 when the window's run loop returns.

## Diagnostic environment variables (Quadra headless)

| Variable | Effect |
|---|---|
| `MACCLASSIC_FAULT_TRACE=1` | Print every bus error, with recent PCs and registers. |
| `MACCLASSIC_SCSI_TRACE=1` | Log NCR 53C96 register traffic. |
| `MACCLASSIC_RAM_DUMP=<file>` | Write guest RAM to a file when the run ends. |
| `MACCLASSIC_WATCH=<lo>-<hi>` | Hex address range; print the first 40 instructions executed in it and a total count. |
