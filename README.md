### Note this software is in early alpha stage. Many things are not finished and may break.

# MacClassic

A Macintosh Classic emulator in Swift, with experimental Macintosh Classic II and
Quadra 700 modes.
The 68000, 68030 and 68040 CPU cores come from the
[M68K](https://github.com/AgentiLoop/M68K) package (1.2.0 or later), fetched by
Swift Package Manager. Macintosh-specific memory and devices stay in this repository.
The emulator remains incomplete; passing tests or exhausting an instruction
budget does not establish full hardware or application compatibility.

## Build and run

Swift Package Manager downloads [M68K](https://github.com/AgentiLoop/M68K) automatically:

```sh
swift build -c release
swift test -c release
```

For a double-clickable local app, run `python3 Tools/build_app.py` and open
`.build/MacClassic.app`. Its executable at `Contents/MacOS/Classic` retains the
command-line interface. The bundle is ad-hoc signed, not notarized, and includes
no ROM or disk images. See `COMMAND_LINE.md` for first-launch setup.

Window sessions now save per-model resolution, turbo, auxiliary image paths and
PRAM. **View > Screen Size** changes resolution with a confirmed restart.
Each session has its own log. Quadra guest soft power-off stops the worker while
leaving the window available for restart or quit.

Example using the local Classic ROM and prepared v3 SCSI image:

```sh
swift run -c release Classic 'ROM/1990-10 - A49F9914 - Mac Classic.rom' 9223372036854775807 --disk IMG/macos755-classic-v3-scsi.img --display --resolution 1024x768
```

Supply your own ROM and disk image. The command assumes those local paths exist.
The large positive instruction limit is a practical long-running budget, not an
unlimited mode. The default limit is 100,000 (`Sources/Classic/main.swift`).

**Command-line options and the Macintosh Classic, Classic II and Quadra 700 modes are
documented in [COMMAND_LINE.md](COMMAND_LINE.md).** In short:

- `--machine classic|classic2|quadra700`: Macintosh Classic, or the experimental
  Macintosh Classic II or Quadra 700. Without it the ROM file decides: its size, and
  for the Classic II its checksum.
- The ROM path and the startup disk are optional once a window has run: each machine
  remembers its ROM and its startup disk, and with no arguments at all a window opens
  with the machine used last.
- `--display`: open a window; otherwise run headless.
- `--disk path` / `--writable-disk path`: attach a read-only or read/write SCSI disk.
- `--resolution`: Classic `512x342|800x600|1024x768`, Quadra `640x480|1024x768`.
- `--thousands` / `--millions`: Quadra 1024×768 deepest colour mode.
- `--snapshot path.png`: save the screen when the run ends.

Click the display to capture the mouse; that first click is not sent to the guest.
Escape releases it, and losing focus releases it too. Command-Q remains a host
quit shortcut. Other supported keys and mouse motion are forwarded to ADB
(`Sources/Classic/MachineDisplay.swift`). A key let go while Command is down is
released in the guest too; AppKit does not dispatch that release to a window, so the
view listens for it itself (`Tests/MacClassicCoreTests/CommandKeyReleaseTests.swift`).

Both machines share one window: the title names the disks in the drives, lights
beside it show drive activity, and the Machine menu switches between the two machines,
changes the ROM, inserts floppy disks and CD-ROMs and changes hard disks
(`COMMAND_LINE.md`, "Drives and the Machine menu"). The window
preserves its last frame after execution halts and reports a halt in an alert. Audio
startup is attempted automatically in display mode; failure is logged without
preventing the window from running, and sound starts again after its output device
changes (`Sources/Classic/ClassicAudio.swift`). Emulation runs on its own thread, paced to the
machine's clock (`Sources/Classic/MachineEmulator.swift`).

On the Quadra 700 an unassigned opcode, a line F opcode that no coprocessor answers and an
instruction at an odd address take their exceptions through the guest's vectors, as on the
hardware, so a crash of the guest is reported by Mac OS rather than halting the emulator
(`Sources/MacClassicCore/Quadra700.swift`, `Tests/MacClassicCoreTests/QuadraGuestExceptionTests.swift`).
The Classic's 68000 takes them the same way by default (M68K 1.2.0; the Classic code sets nothing).

Headless exit codes are 0 for normal completion/STOP, 1 for an execution diagnostic,
and 2 for argument/load/snapshot errors. Display mode returns 0 when its run loop
returns; this does not certify guest boot success (`Sources/Classic/main.swift`).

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
- **Storage:** READ(6)/READ(10) and opt-in WRITE(6)/WRITE(10), with PIO and
  pseudo-DMA DATA OUT. Read-only targets still reject writes. Writable targets
  clear MODE SENSE's protection bit; formatting and mode selection remain unsupported
  (`Sources/MacClassicCore/SCSIDisk.swift:90–125`;
  `Sources/MacClassicCore/NCR53C80.swift:175–206`).
- **VIA:** ports, timers, interrupt flags and external serial shifting. Internal
  shift clocks, timer 2 pulse counting, PB7 timer output, handshake output modes
  and input latches remain unmodelled (`Sources/MacClassicCore/VIA6522.swift:1–10`).
- **Serial ports:** the Z8530 sends with nothing on either line. The Serial Driver's
  asynchronous characters and LocalTalk's SDLC frames leave at their baud rate and are
  lost, and the transmit interrupt reaches the processor: level 2 on the Classic,
  level 4 on the Quadra 700. Nothing is ever received and the handshake inputs never
  change. On the Classic, synchronous modes other than BRG-clocked SDLC, Send Abort and
  local loopback still stop the machine (`Sources/MacClassicCore/SCC8530.swift`).
- **Floppy:** idle SWIM register state and motor shutdown delay, without attached
  drives or disk transfers (`Sources/MacClassicCore/SWIM.swift:1–25,68–104`). The
  Both machines instead have two floppy drives that bypass the SWIM, a CD-ROM drive
  and a second hard disk, all reachable from the window's Machine menu; see
  `COMMAND_LINE.md`, "Drives and the Machine menu".

### Quadra 700 colour-mode compatibility

At 1024×768, a user reported Calculator drawn wrongly in **millions of colours**
and correctly in **256 colours** and **thousands of colours** (GitHub issue 1).
Automated runs have not reproduced it. `quadraCalculatorDrawsAlikeInEveryColorDepth`
(`Tests/MacClassicCoreTests/QuadraCalculatorTests.swift`, opt-in with the Quadra ROM
and a System 7.5 image) opens Calculator in each of the three depths, works out
57 + 8 with the mouse and 9 × 9 on the keypad, drags the window across the 2 MB line
of the millions raster, deactivates and reactivates it, and changes the depth under
it. Every step shows the same picture in all three depths, and the Metal path shows
the same pixels as the CPU decoder. After the change of depth the digits are left
out of the comparison, for the second reason below. These runs do not look at the
live window, so the issue stays open and `--thousands` stays available.

The same runs found two things that the guest's own code does to Calculator, not the
video emulation:

- The close box is drawn 10×10 instead of 11×11, in every depth, until something has
  plotted an icon since startup; the improper-shutdown alert does. The ROM's
  rounded-window definition reuses the `IconBitmap` global without setting its top
  left corner, which every other user of that global in the ROM clears.
- After a change of depth the display can come up empty. Seen going from millions to
  256 colours after a sum and a drag: the string that Calculator passes to
  `StringWidth` was overwritten while the font loaded for the new depth, so
  `DrawString` got an empty string. The digits were back at the next redraw.

### Writable boot disks

Make a separate working copy once; reuse that copy on later launches:

```sh
cp -n IMG/macos755-classic-v3-scsi.img IMG/macos755-classic-writable.img
swift run -c release Classic 'ROM/1990-10 - A49F9914 - Mac Classic.rom' 9223372036854775807 --writable-disk IMG/macos755-classic-writable.img --display --resolution 1024x768
```

Completed SCSI writes are written and synchronized to the working file before
success is returned, in both headless and display modes. Saving does not depend
on a window-close or quit handler. A reset discards an incomplete DATA OUT transfer,
not completed writes. Host write/sync errors propagate as execution diagnostics
instead of reporting success (`Sources/MacClassicCore/SCSIDisk.swift:130–140,175–181`).
An exclusive advisory lock rejects a second writable opener of the same file;
other software can ignore advisory locks. Core value copies share file effects
and are not independent disk snapshots (`Sources/MacClassicCore/SCSIDisk.swift:32–38,151–163`).

**Shut down inside Mac OS before closing the emulator.** Write-through does not
flush the guest's filesystem caches or make multi-sector writes crash-atomic.
Force-quit, an instruction limit, host I/O failure or power loss can leave the
working image inconsistent; keep the original and backups. The bounded reopen
check below encountered Mac OS's improper-shutdown warning after an instruction
limit. No clean guest-shutdown acceptance test was performed.

### Host-to-guest Desktop copies

Both display windows accept copy-only file/folder drops after the **Desktop Import**
background helper starts inside System 7. The helper creates real files on the guest
Desktop through the guest File Manager; the host does not edit a mounted HFS volume.
The shared window handler reports queued/completed/failed transfers in its subtitle
(`Sources/Classic/MetalScreenView.swift:19–55`; `Tools/DesktopImport.c:81–139`).

**One-time setup:** shut down the guest and close the emulator. Install into a new
image, keeping the source as a backup. The installer rebuilds the HFS partition;
use a disposable copy first, not your only copy of a customized system. It retains
the partition map/driver and verifies ordinary files' forks and type/creator after
rebuilding (`Tools/build_desktop_import.py:43–86`). Requires `m68k-elf-gcc`, its
binutils, and Python `machfs`/`macresources`:

```sh
brew install m68k-elf-gcc
python3 -m venv /tmp/macclassic-import-venv
/tmp/macclassic-import-venv/bin/pip install machfs
/tmp/macclassic-import-venv/bin/python Tools/build_desktop_import.py IMG/macos755-classic-v3-scsi.img IMG/classic-desktop-import.img
swift run -c release Classic 'ROM/1990-10 - A49F9914 - Mac Classic.rom' 9223372036854775807 --writable-disk IMG/classic-desktop-import.img --display
```

An image that already has the helper is upgraded where it lies, without rebuilding
the volume: `Tools/build_desktop_import.py IMG/my-disk.img --in-place` overwrites the
helper's code and keeps the previous image as `my-disk.img.before-helper-upgrade`.
Helpers installed before December 1, 2026 never answered the Finder's Quit request, so
**Special > Shut Down and Restart did nothing** while they ran; upgrade those images.

For Quadra, repeat installation with a known-bootable **Quadra** source image and a
separate new output, then launch that output with `--machine quadra700`, the Quadra
ROM, `--writable-disk`, and `--display`. The installer does not repair an invalid
boot driver. Do not share a writable image between running emulators. The helper is
installed in `System Folder:Startup Items`; dismiss any startup warning and wait
for startup applications to launch before dropping files. Press Escape to release
captured host input. Existing working images are not automatically upgraded.

#### Checking and repairing a disk image

If the Finder reports **The disk "Untitled" cannot be used, because it cannot be
found**, or after any unclean stop, shut the guest down, quit the emulator and run:

```sh
python3 Tools/repair_hfs.py IMG/my-disk.img            # list problems only
python3 Tools/repair_hfs.py IMG/my-disk.img --repair   # fix them in place
```

Repair needs only the Python standard library. It keeps every file where it is,
rebuilds the catalog B-tree, counts and allocation bitmap, verifies the result and
leaves the previous bytes in `my-disk.img.before-repair`. It stops without writing
when a fix would need guessing (items in folders that no longer exist, overlapping
files, a damaged extents tree).

Cause of that Finder error: `machfs`, which the image tools use to rebuild a
volume, writes catalog thread records only as long as the name they hold, while
Mac OS rewrites them in place at the full 46 bytes. With the QuickTime extension
enabled, System 7.5.5 was traced renaming such a boot volume to each Recent Items
alias's volume name and back during startup; the rename leaves the root directory
recorded under a name that does not exist. `Tools/build_desktop_import.py` and
`Tools/prepare_classic_system.py` now pass their output through the same repair,
so new images do not carry the short records. Images built earlier do until they
are repaired; the check reports them.

**Please insert the disk: System 7.5.5 Update** at startup, or **Sorry, a system error
occurred. "General Controls"** (address error on the Classic, bus error on the Quadra)
on an image that worked before the floppy drives existed, comes from aliases the
system installers left in `System Folder:Apple Menu Items:Recent Applications` and
`Recent Documents`. They point at the installers' disks. Apple Menu Options resolves
every alias in its folder when it finds the folder changed at startup, which is the
case for an image that has not started up since the install or that `machfs` rebuilt.
For an absent ejectable disk the Alias Manager then asks for the disk if the machine
has a floppy drive; so early in startup the dialog can end in the system error instead.
Remove those aliases, and nothing else, with:

```sh
python3 Tools/repair_hfs.py IMG/my-disk.img --remove-stale-aliases
```

It deletes the alias files under Apple Menu Items whose target volume has another
name and another creation date than the image's own, repairs as above, and leaves
the previous bytes in `my-disk.img.before-alias-removal`. Both image tools now leave
such aliases out of the images they build.

Limits and behavior (`Sources/MacClassicCore/DesktopTransfer.swift:7–109`;
`Tools/DesktopImport.c:81–139`):

- Copies regular files, nested folders, data/resource forks and file type/creator.
  Host originals are not moved. Other extended attributes, permissions, dates and
  Finder flags are not transferred; archives such as MacBinary are not unpacked.
- One pending drop, at most 64 MiB including framing and 4,096 files/folders.
- Mac Roman names of at most 31 bytes; relative paths at most 254 bytes.
  Colons in names and symbolic links are rejected.
- Existing guest names are not overwritten or merged. An error can leave a partial
  copy; remove or rename it in the guest before retrying. Success is reported after
  closing files and flushing the guest volume. Still shut down inside Mac OS before
  quitting the emulator.

Verification: real-ROM headless tests passed on Classic and Quadra using disposable
System 7.5.5 images. Each imported a standalone file, a folder containing a 10,000-byte
file with a 9,000-byte resource payload, an empty file and an empty subfolder. A second
copy rejected an existing name with error -48. Reopening each disk with `machfs`
verified data/resource payloads, TEXT/ttxt metadata, hierarchy and the unchanged
collision target. This is disk-reopen verification, not a clean-shutdown/reboot test.
The release suite passed 134 tests with the local Classic ROM enabled. Manual
The opt-in Quadra guest round-trip test verifies immediate Desktop labels after
import, without rebooting. The helper yields through startup before advertising
readiness, avoiding an early-drop race with Finder initialization. Existing images
need the updated helper (`Tools/build_desktop_import.py IMAGE --in-place`, offline).
This test does not itself exercise a real Finder-to-window drag gesture.
The opt-in guest regression requires a **fresh disposable image on every run**:

```sh
MACCLASSIC_IMPORT_TEST_DISK=/absolute/path/to/fresh-import-image.img \
MACCLASSIC_IMPORT_TEST_ROM=/absolute/path/to/classic.rom \
swift test -c release --filter guestDesktopImporterRoundTrip
# For Quadra, also set MACCLASSIC_IMPORT_TEST_QUADRA=1 and use its ROM/image.
```

### RTC/PRAM

There are 256 session-local parameter bytes with legacy/extended serial addressing
and write protection. The 20 original PRAM bytes are the cells at extended addresses
$08–$0B and $10–$1F, as on the real chip, so the ROM's `NuMc` signature at $0C–$0F
survives and a guest Restart keeps its settings.

The Quadra 700 starts each launch with 32-Bit Addressing on (signature, startup-device
defaults and memory flags pre-set in PRAM). From blank PRAM the ROM would start
System 7 in 24-bit mode with 8 MiB usable out of 36 MiB; StuffIt Expander 5.5, for
one, then quits without a message on archives that need a 2 MiB buffer. Turning the
option off in the Memory control panel lasts until the emulator is quit. VIA PB0 carries data, PB1 clock, and PB2 active-low select;
ORB and DDRB writes update effective pin levels. Undriven controls are assumed high.
Reset cancels a transfer and clears serial output while retaining parameter bytes,
stored seconds and protection (`Sources/MacClassicCore/RTCParameterRAM.swift:5–87`;
`Sources/MacClassicCore/MacintoshBus.swift:36–43,166–172,229–237`).

On both machines the seconds register is set from the host's local time at launch and
advances once per emulated second; it can be read and written. The guest's clock
therefore drifts from the host's whenever emulation is paused, slowed or in turbo.
PRAM persistence across launches remains unfinished.
This is a serial PRAM subset, not a complete real-time clock
(`Sources/MacClassicCore/RTCParameterRAM.swift:5–23,54–82`).

## Verification

The release suite passed 104 tests with local-ROM tests enabled during the writable
disk update. To include those tests:

```sh
MACCLASSIC_TEST_ROM="$PWD/ROM/1990-10 - A49F9914 - Mac Classic.rom" swift test -c release
```

Writable-disk regressions cover sector counts, bounds, read-only protection,
short/long payload rejection, reset aborts, PIO readback, DMA word lanes,
synchronized file contents, reopening, and exclusive locking
(`Tests/MacClassicCoreTests/WritableDiskTests.swift:5–169`).
A default-resolution headless run of 160 million instructions using a temporary
copy of the v3 SCSI image reached Finder menu/desktop text (PNG OCR), with
591,872 bytes written and no execution diagnostic. The original image's SHA-256
was unchanged. A second 160-million-instruction run reopened the modified copy
and showed Mac OS's improper-shutdown warning after the first budget-limited exit.
This verifies guest writes and reopening, not clean shutdown or broad compatibility.

Existing framebuffer tests cover bit order, row boundaries, bank selection, reset
and overlay independence (`Tests/MacClassicCoreTests/FramebufferTests.swift:4–39`).
RTC tests cover parameter addressing, protection, DDR-driven clocks, idle ADB status
and interrupted transfers (`Tests/MacClassicCoreTests/RTCParameterRAMTests.swift:48–135`).
No new interactive GUI or listening verification was performed.
Interactive larger-mode dragging/scrolling, cursor restoration, host input scaling
and audio listening remain acceptance checks as recorded in `EXPERIMENTAL_VIDEO.md`.

## Source-reference provenance

Historical implementation notes name MAME's `src/mame/apple/mac128.cpp`,
`macscsi.cpp`, `macrtc.cpp`, and `src/devices/machine/6522via.cpp`, `swim1.cpp`,
`z80scc.cpp`, plus Mini vMac's `ADBEMDEV.c`, `SCRNHACK.h` and `ROMEMDEV.c`.
These names preserve reference provenance, not a reproducible source comparison:
the old notes did not record upstream revisions. The earlier documentation update
made no claim of fresh external-source retrieval or hardware parity. Obsolete
cycle-relative line citations and temporary screenshot claims were removed;
older milestone text remains available in Git history.
The writable-disk tests verify the implemented transfer-length conventions;
full SCSI conformance and hardware validation are not claimed.

## License

MacClassic is released under the MIT License. See `LICENSE` for the full text.

Copyright (c) 2026 Todd Bruss.

The license covers this project's software and documentation, not Apple ROMs,
Mac OS software, or third-party disk-image contents. Supply those separately.
Dependencies retain their own licenses.
