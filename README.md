# MacClassic

A Macintosh Classic emulator in Swift using the sibling `../M68K` package for
processor code. Macintosh-specific memory and devices stay in this repository.
The emulator remains incomplete; passing tests or exhausting an instruction
budget does not establish full hardware or application compatibility.

## Build and run

Run from this directory with the M68K checkout alongside it:

```sh
swift build -c release
swift test -c release
```

Example using the local Classic ROM and prepared v3 SCSI image:

```sh
swift run -c release MacClassicProbe 'ROM/1990-10 - A49F9914 - Mac Classic.rom' 9223372036854775807 --disk IMG/macos755-classic-v3-scsi.img --display --resolution 1024x768
```

Supply your own ROM and disk image. The command assumes those local paths exist.
The large positive instruction limit is a practical long-running budget, not an
unlimited mode. The default limit is 100,000 (`Sources/MacClassicProbe/main.swift:59–65`).

Options (`Sources/MacClassicProbe/main.swift:24–82`):

- `--disk path`: attach an image read-only as SCSI ID 0.
- `--display`: open the AppKit frontend.
- `--resolution 512x342|800x600|1024x768`: default 512×342, or an experimental
  larger monochrome desktop. Experimental modes require the exact A49F9914 ROM
  hash and patch an in-memory copy only (`Sources/MacClassicCore/ClassicVideoMode.swift:43–89`).
- `--snapshot path.png`: save a PNG on an execution diagnostic, terminal STOP or
  instruction-limit completion. Headless snapshots work too. Closing the display
  window alone does not save a snapshot (`Sources/MacClassicProbe/main.swift:84–105`;
  `Sources/MacClassicProbe/ClassicDisplay.swift:240–277`).

Click the display to capture input; that first click is not sent to the guest.
Escape releases input, and losing focus releases it too. Command-Q remains a host
quit shortcut. Other supported keys and mouse motion are forwarded to ADB
(`Sources/MacClassicProbe/ClassicDisplay.swift:45–139,187–190,256–267`).

The window preserves its last frame after execution halts and reports the reason
in its title. Audio startup is attempted automatically in display mode; failure
is reported without preventing the window from running. Pacing runs one emulated
raster frame per host timer tick, without a catch-up loop
(`Sources/MacClassicProbe/ClassicDisplay.swift:207–253`).

Headless exit codes are 0 for normal completion/STOP, 1 for an execution diagnostic,
and 2 for argument/load/snapshot errors. Display mode returns 0 when its run loop
returns; this does not certify guest boot success (`Sources/MacClassicProbe/main.swift:59–105`).

## Implemented scope and limits

- **Memory:** 4 MiB RAM, 512 KiB ROM, 24-bit bus addresses, big-endian access,
  and a startup ROM overlay released by low-memory writes. Reset restores the
  overlay without erasing RAM. Absent high-memory reads return an assumed zero,
  not an electrical open-bus model (`Sources/MacClassicCore/MacintoshBus.swift:17–20,100–132,135–175,229–237`).
- **Display:** default 512×342 packed monochrome framebuffer; PA6 selects the RAM
  bank, and video reads bypass the CPU overlay. Larger modes use a separate video
  aperture (`Sources/MacClassicCore/MacintoshBus.swift:47–75,92–110`). See
  `EXPERIMENTAL_VIDEO.md` for patch details and previously recorded boot/corner checks.
- **Timing and sound:** VIA clocking, CA1 vertical blanking, a CA2 1 Hz square wave,
  device advancement during STOP, and scanline-sampled mono audio. The CA2 signal
  is separate from the stored RTC seconds value. Sound is a PCM approximation,
  not an analog circuit simulation (`Sources/MacClassicCore/MacintoshClassic.swift:4–47,75–125`;
  `Sources/MacClassicCore/MacintoshBus.swift:77–89`).
- **Storage:** read-only SCSI image attachment and READ(6)/READ(10) disk commands;
  writes and formatting return write-protection errors. Guest disk changes are
  not persisted (`Sources/MacClassicProbe/main.swift:74–77`;
  `Sources/MacClassicCore/SCSIDisk.swift:17–20,69–95`).
- **VIA:** ports, timers, interrupt flags and external serial shifting. Internal
  shift clocks, timer 2 pulse counting, PB7 timer output, handshake output modes
  and input latches remain unmodelled (`Sources/MacClassicCore/VIA6522.swift:1–10`).
- **Floppy:** idle SWIM register state and motor shutdown delay, without attached
  drives or disk transfers (`Sources/MacClassicCore/SWIM.swift:1–25,68–104`).

### RTC/PRAM

There are 256 session-local parameter bytes with legacy/extended serial addressing
and write protection. VIA PB0 carries data, PB1 clock, and PB2 active-low select;
ORB and DDRB writes update effective pin levels. Undriven controls are assumed high.
Reset cancels a transfer and clears serial output while retaining parameter bytes,
stored seconds and protection (`Sources/MacClassicCore/RTCParameterRAM.swift:5–87`;
`Sources/MacClassicCore/MacintoshBus.swift:36–43,166–172,229–237`).

The seconds register starts at zero and can be read/written, but does not tick.
Host-time synchronization and PRAM persistence across launches remain unfinished.
This is a serial PRAM subset, not a complete real-time clock
(`Sources/MacClassicCore/RTCParameterRAM.swift:5–23,54–82`).

## Verification

The release suite passed 99 tests with local-ROM tests enabled during this
documentation update. To include those tests:

```sh
MACCLASSIC_TEST_ROM="$PWD/ROM/1990-10 - A49F9914 - Mac Classic.rom" swift test -c release
```

Existing framebuffer tests cover bit order, row boundaries, bank selection, reset
and overlay independence (`Tests/MacClassicCoreTests/FramebufferTests.swift:4–39`).
RTC tests cover parameter addressing, protection, DDR-driven clocks, idle ADB status
and interrupted transfers (`Tests/MacClassicCoreTests/RTCParameterRAMTests.swift:48–135`).
These are existing implementation tests, not new features added by this documentation change.
No new GUI boot, screenshot, accessibility or listening verification was performed.
Interactive larger-mode dragging/scrolling, cursor restoration, host input scaling
and audio listening remain acceptance checks as recorded in `EXPERIMENTAL_VIDEO.md`.

## Source-reference provenance

Historical implementation notes name MAME's `src/mame/apple/mac128.cpp`,
`macscsi.cpp`, `macrtc.cpp`, and `src/devices/machine/6522via.cpp`, `swim1.cpp`,
`z80scc.cpp`, plus Mini vMac's `ADBEMDEV.c`, `SCRNHACK.h` and `ROMEMDEV.c`.
These names preserve reference provenance, not a reproducible source comparison:
the old notes did not record upstream revisions. This update makes no claim of
fresh external-source retrieval or hardware parity. Obsolete cycle-relative line
citations and temporary screenshot claims have been removed from this README;
older milestone text remains available in Git history.
