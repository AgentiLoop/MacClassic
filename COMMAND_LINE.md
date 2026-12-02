# Classic command line

The `Classic` executable runs a **Macintosh Classic** (MC68000, the default), an
experimental **Macintosh Classic II** (MC68030) or an experimental **Quadra 700**
(MC68040), headless or in a window. The CPU
cores come from [M68K](https://github.com/AgentiLoop/M68K) 1.1.4 or later.

```sh
swift build -c release
.build/release/Classic [ROM path] [instruction limit] [options]
# or: swift run -c release Classic [ROM path] [instruction limit] [options]
```

ROMs and disk images are not included; supply your own.

## App bundle

Run `python3 Tools/build_app.py` to create `.build/MacClassic.app`, signed locally
with an ad-hoc signature (not notarized for distribution). Double-click it to open
a window. The same CLI remains available at
`.build/MacClassic.app/Contents/MacOS/Classic`; all options below still apply.
No ROMs or disk images are copied into the bundle. Bundle preferences are separate
from those of the unbundled executable, so select your ROM and disk on first launch.

Windows remember screen size, turbo, the processor upgrade, second hard disk, floppy
images and CD image per model. Explicit command-line options override those defaults. Headless runs
do not restore this media or these window settings. Missing images are skipped;
unreadable or locked remembered auxiliary images leave their drives empty and
produce a combined startup warning without blocking the other drives. An invalid
image explicitly named on the command line remains a launch error (exit status 2).
Use **View > Screen Size** to change resolution (with a confirmed restart).
PRAM's 256 bytes are saved per model when the emulation worker stops and restored
on its next window launch. Force-killing the process does not guarantee saving.
Concurrent windows of the same model use the last PRAM state saved.
Physical CD devices are not remembered. `--no-disk` still suppresses only SCSI ID 0.
Logs now have separate model/process/session filenames in `~/Library/Logs/MacClassic`;
**View > Show Log in Finder** reveals the current file. Old logs are not auto-deleted.

## Which Macintosh, which ROM and which startup disk

A window remembers the machine it last ran and, for each machine, the ROM and the
startup hard disk it last used, so the ROM path and `--disk`/`--writable-disk` are only
needed the first time or to override what is remembered.

- **With no arguments at all** a window opens with the machine used last, its ROM and
  its startup disk.
  If no ROM is remembered yet, a file panel asks for one, and the ROM chosen decides
  the machine: a 512 KiB file starts the Macintosh Classic, or the Classic II when its
  first four bytes are the Classic II ROM's checksum, 3193670E; a 1 MiB file the Quadra 700.
- **With a ROM path and no `--machine`** the file decides the machine in
  the same way.
- **Without a ROM path** the ROM remembered for the machine is used (`--machine`, or
  the Classic). Headless runs use what is remembered but never change it; with nothing
  remembered they stop with an error instead of asking.
- **A window without `--disk` or `--writable-disk`** starts up from the disk that machine
  last had as its startup disk in a window, whether it came from the command line or
  from **Machine > Startup Hard Disk…**. It is attached as it was then: a disk given with
  `--disk` stays read-only. If the image is gone the drive is empty; if it cannot be
  opened (for one, another emulator has it open) the window opens without it and says so.
  `--no-disk` opens the window with an empty drive instead; the disk stays remembered
  for the next launch. Headless runs never attach a remembered disk.
- **In the window**, **Machine > Model** switches between the three machines and
  **Machine > ROM** changes the ROM; see "Drives and the Machine menu".

A ROM is read once, when the Macintosh is switched on, so changing it restarts the
Macintosh. Only the A49F9914 (Classic), 3193670E (Classic II) and 420DBFF3 (Quadra 700)
ROMs have been run.
The stored checksum is verified before execution (the first 256 KiB for Classic,
the whole file for the Classic II and the Quadra). This rejects corruption in the checked region, not every
incompatible ROM or alteration outside that region. The ROM file is never written.

## Arguments

| Argument | Meaning |
|---|---|
| `[ROM path]` | A 512 KiB Macintosh Classic or Classic II ROM, or a 1 MiB Quadra 700 ROM. Optional once a window has remembered one; see above. A lone number that names no file is taken as the instruction limit. |
| `[instruction limit]` | Optional number of instructions to run. Default 100,000 headless and `0` with `--display`. `0` means unlimited and is accepted with `--display` or for the Quadra and the Classic II; for a long Classic session use a large number such as `9223372036854775807`. |

## Options

| Option | Classic | Quadra 700 | Meaning |
|---|---|---|---|
| `--machine classic\|classic2\|quadra700` | ✓ | ✓ | Which machine to emulate (`classic2` is the Macintosh Classic II, which takes the options in the Classic column except `--resolution`). Without it, the ROM file decides; without a ROM path either, the machine a window used last (headless: the Classic). |
| `--display` | ✓ | ✓ | Open a window with keyboard, mouse and sound. Without it the run is headless and prints registers at the end. |
| `--disk <image>` | ✓ | ✓ | Attach a disk image read-only as SCSI ID 0. |
| `--writable-disk <image>` | ✓ | ✓ | Attach a disk image read/write as SCSI ID 0. The file is changed in place; use a copy. Cannot be combined with `--disk`. |
| `--no-disk` | ✓ | ✓ | With `--display`, start with nothing at SCSI ID 0 instead of the startup disk the machine last used. It does not forget that disk, and it does not apply to a machine switched to later with **Machine > Model**. Without `--display` it changes nothing, since headless runs attach only what is named. Cannot be combined with `--disk` or `--writable-disk`. |
| `--resolution <WxH>` | `512x342` (default), `800x600`, `1024x768` | `640x480` (default), `1024x768` | Screen size. Non-default sizes patch an in-memory copy of the ROM and require the exact supported ROM. |
| `--thousands` / `--millions` | — | with `--resolution 1024x768` | Deepest colour mode offered at 1024×768 (default `--millions`). Only one can be given. |
| `--second-disk <image>` | ✓ | ✓ | Attach a second hard disk image as SCSI ID 1, written in place when the file is writable. |
| `--cd <image>` | ✓ | ✓ | Start with a CD-ROM image in the drive at SCSI ID 3. |
| `--floppy <image>`, `--floppy2 <image>` | ✓ | ✓ | Start with a floppy disk image in floppy drive 1 or 2. A startup disk is started from. Any other disk mounts once Mac OS is running, as if it had been inserted then. |
| `--turbo` | with `--display` | with `--display` | Start unthrottled: as many instructions a second as the host manages, instead of the emulated rate (19.6 million on the Quadra, the 7.8336 MHz clock on the Classic). Guest clocks and timers run fast and sound is muted while it is on. **Machine > Turbo** (Control-Command-T) switches it at any time. |
| `--cpu-upgrade` | — | ✓ | Fit a Sonnet QuadDoubler, a 50 MHz 68040, in place of the 25 MHz one: 39.2 million instructions per emulated second instead of 19.6. See "Quadra 700 mode". Also **Machine > Sonnet QuadDoubler (50 MHz 68040)**. |
| `--snapshot <file.png>` | ✓ | ✓ | Save the screen as a PNG when the run ends (instruction limit, halt or STOP). Closing the window does not save one. |

Unknown options, missing values and invalid combinations print an error and exit
with status 2. `--help` prints the usage line. Running with no arguments opens a window,
as described above.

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

## Macintosh Classic II mode (experimental)

Emulates a Macintosh Classic II: MC68030 with its MMU and the optional MC68882
(untimed, 2.35 million instructions per emulated second), 10 MiB RAM, the 512×342
monochrome screen, the Eagle gate array (memory controller, VIA, pseudo-VIA and sound
FIFO), an Egret for ADB, clock and parameter RAM, NCR 5380 SCSI, an SCC, a CD-ROM
drive and two floppy drives through the replacement driver. Mac OS 7.5.5 starts up to
the Finder with keyboard, mouse and the startup sound.

```sh
# The Classic II ROM names the machine; a disk image a universal ROM accepts
.build/release/Classic 'ROM/1991-10 - 3193670E - Classic II.ROM' \
    --disk IMG/macos755-quadra700.img --display
```

What it is and is not:

- **Startup disk.** Like the Quadra's ROM, this ROM loads a disk's driver only when its
  partition map entry names the processor `68000` and carries the driver's checksum.
  The Quadra images here have both; an image made for the Classic alone needs
  `python3 Tools/fix_driver_checksum.py image` first (it rewrites those two fields).
- **Egret.** The protocol is emulated, not the 68HC05's firmware: the pseudo commands
  the ROM and System 7.5.5 were seen to send, ADB with autopoll, the clock, parameter
  RAM (kept between window launches) and the one-second tick. Delays are invented.
- **FPU.** The MC68882 is always fitted. The ROM looks for it in CPU space, which this
  bus cannot tell from RAM, and finds one either way; without one fitted the System
  stops with error 10 at its first floating-point instruction.
- **Two stand-ins for the MC68030's pipeline and translation cache**, which the CPU core
  does not model and this ROM relies on: the `JMP (An)` after a `PMOVE` that turns
  translation on is made at once, and a root pointer loaded while translation is on
  waits for the `PMOVE` to TC that follows it (`_SwapMMUMode`).
- **Speed** is an assumption: three instructions to each VIA clock, from the Classic II
  being about 60% as fast as a Macintosh SE/30. Turbo ran about 20 million instructions
  a second on an Apple M4.
- **ROM patch.** MAME's patch for a fault in this ROM (a jump through a table, taken
  with 32-bit addressing on) is applied to the copy in memory.
- **Not there:** the SCC's interrupt, the SWIM chip (floppies go through the replacement
  driver, as on the other machines), bus errors for empty address space, soft power
  (the Classic II has a power switch; Shut Down ends at "you may now switch off"),
  other screen sizes, sound input. Sound volume follows the DFAC byte the System sends.
- **Tried:** starting up from the Quadra image and from a copy of a Classic image with
  its driver entry repaired, in headless runs and in a window (2.3 MIPS paced), Return
  answering an alert and the pointer following the mouse in a test. Applications, 32-bit
  addressing, writing to a disk, floppies and the CD-ROM drive have not been tried.

Headless diagnostics: `MACCLASSIC_EGRET_TRACE=1` prints every Egret packet,
`MACCLASSIC_SCSI_TRACE=1` the 5380's register traffic, `MACCLASSIC_WATCH=<lo>-<hi>` the
registers and the program counters that led to the first instruction in that range,
`MACCLASSIC_RAM_DUMP=<file>` RAM at the end (the soldered 2 MiB first), and
`MACCLASSIC_STOP_ON_ILLEGAL=1` halts at an unassigned opcode.

## Quadra 700 mode (experimental)

Emulates a Quadra 700: MC68040 (untimed, about 19.6 million instructions per
emulated second), 36 MiB RAM (32-bit addressing on at every launch), DAFB colour video, two VIAs, NCR 53C96 SCSI, EASC
stereo sound, ADB, SCC, SONIC registers, a CD-ROM drive and two floppy drives (see below). In `--display`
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

`--cpu-upgrade` fits a Sonnet QuadDoubler, which ran a 50 MHz MC68040 on the logic
board's 25 MHz bus. The CPU core counts no cycles, so the upgrade is modelled as twice
the instructions in the same emulated time (39,168,000 a second), memory and device
accesses included: the most the card could give, not a measurement of one. Timers,
video, sound and the clock keep their rates, so the Macintosh runs programs faster
without its clock running fast, unlike `--turbo`. The host has to manage that rate; an
Apple M4 does. Headless, the same emulated time takes twice the instruction limit.

```sh
# QuadDoubler in a window
.build/release/Classic 'ROM/1991-10 - 420DBFF3 - Quadra 700&900 & PB140&170.ROM' \
    --machine quadra700 --disk IMG/macos755-quadra700.img --display --cpu-upgrade
```

`1024x768` patches an in-memory copy of the 420DBFF3 ROM and gives the DAFB 4 MB
of VRAM; it is not a stock Quadra monitor mode. Disk images need an Apple
partition map with a 68000 driver; `Tools/prepare_scsi_disk.py` builds one.

## In the window

- Click the screen to capture the mouse; that click is not sent to the Mac.
- **Escape** releases the mouse. Switching away from the window releases it too.
- The keyboard goes to the Mac whenever the window is in front, captured or not.
- **Command-Q** quits the emulator; other Command combinations go to the Mac.
  The window's own shortcuts use Control-Command.
- When execution stops, the last frame stays on screen, and an alert reports a halt.
- Sound restarts by itself when its output stops: macOS stops an application's sound
  when the output device or its format changes (headphones, a display with speakers
  going to sleep, another device chosen in System Settings). The log notes each
  restart. If there is no usable output, the window runs silent and tries again every
  two seconds while the Mac makes sound. Checked by moving the emulator's own output
  between devices; changing the system's default device has not been tried.

Both machines have the same window: emulation on its own thread paced to real time,
the title and drive lights described below, and the Machine and View menus.

## Drives and the Machine menu

Both machines have two floppy drives, a CD-ROM drive and room for a second hard
disk. The window's title names what is in each drive (`HD`, `HD2`, `FD1`, `FD2`, `CD`), and
lights at the left of the title bar show activity: green for reading, orange for
writing, gray when idle. Instruction counts, speed and the program counter are not in
the title: they are written every ten seconds, with media changes and the registers
at a halt, to `~/Library/Logs/MacClassic/Quadra700.log` or `MacintoshClassic.log`
(**View > Show Log in Finder**). **View > Show Speed** puts the speed at the right of the title bar.

| Machine menu | What it does |
|---|---|
| Model | Macintosh Classic, Macintosh Classic II or Quadra 700; the one running is checked. Choosing another switches the first off, takes its disks out of the drives and starts the other in the same window from the ROM it last used (a file panel asks the first time) and from the startup disk it last had; without one the drives start out empty. If Mac OS still has a writable disk mounted, the same warning as at Quit appears first. The screen size carries over when the other machine has it too. |
| ROM | Names the ROM in use and its checksum. **Choose ROM…** and **Recent ROMs** (those of this machine's size) build the machine again around another ROM and restart it after asking; hard disks, floppy disks and the CD stay in their drives. A file of the wrong size is refused. So is any ROM but the exact one at `800x600` or `1024x768`, which are patches for that ROM. |
| Floppy Drive 1, Floppy Drive 2 | One submenu for each floppy drive, with the four items below. |
| ↳ New Disk… | Creates a floppy image (1.4 MB or 800K) already formatted for Mac OS under the name you give, and inserts it in that drive. No initializing in Mac OS is needed. |
| ↳ Insert Disk… (⌃⌘F for drive 1, ⇧⌃⌘F for drive 2), Recent Disks | Puts a floppy image in the drive: 400K, 800K, 720K or 1.4 MB of raw sectors, or a Disk Copy 4.2 file. Writable files are written in place and locked against other programs; read-only files appear locked to Mac OS. |
| ↳ Eject | Takes it out. Dragging the disk to the Trash in Mac OS does the same and is the safe way; the menu asks first if Mac OS still has the disk mounted. |
| Insert CD-ROM Image… (⌃⌘D), Recent CD-ROM Images | Puts an image of a whole disc in the CD-ROM drive (SCSI ID 3). The image can hold HFS, HFS Plus or ISO 9660; Mac OS mounts what its own extensions read. System 7.5.5 reads HFS, and ISO 9660 with Foreign File Access, but not HFS Plus. |
| Insert CD-ROM Disc | Lists the discs in optical drives connected to this Mac and reads the chosen one directly. Data discs only. |
| Eject CD-ROM | Takes the disc or image out. |
| New Hard Disk… | Creates a formatted hard disk image of 20 to 320 MB and attaches it as the second hard disk, restarting the Macintosh. The image gets a partition map, an empty HFS volume, and the disk driver copied from the startup disk's image, since Apple's driver is not part of this project. An attached hard disk is held in memory, so a 320 MB disk uses that much. |
| Startup Hard Disk…, Second Hard Disk…, Recent Hard Disks, Remove Second Hard Disk | Changes the image at SCSI ID 0 or 1. Mac OS finds hard disks when it starts, so each of these restarts the Macintosh after asking. Images are written in place when the file is writable. |
| Restart Macintosh (⌃⌘R) | The reset switch. Also starts the machine again after a halt or Shut Down. |
| Turbo (⌃⌘T) | Unthrottled speed; see `--turbo`. |
| Sonnet QuadDoubler (50 MHz 68040) | Quadra 700 only; checked while fitted. Fits or takes out the processor upgrade (`--cpu-upgrade`) and restarts the Macintosh after asking, as a change of ROM does; the disks stay in their drives. |

How the drives work:

- **CD-ROM** is a SCSI drive that identifies as the Sony mechanism of an AppleCD, so
  the Apple CD-ROM extension drives it. A disc is one data track; audio is not played.
- **Floppy** has no SWIM chip behind it. The ROM's `.Sony` driver is replaced in memory
  by a small driver (`Tools/FloppyDriver.c`) that reads and writes sectors through an
  emulator port, so any system that uses the ROM driver sees ordinary floppy drives.
  There are two, numbered 1 and 2 as Mac OS numbers the internal and external drive. A
  real Quadra 700 has one and no connector for another; a real Classic has one and a
  port for a second. The driver is 68000 code, the same on both machines. Both can hold a disk at once,
  and files copy between them. One image cannot be in both drives.
  A real Macintosh ejects a floppy it finds at power-on that is not a startup disk.
  Here the driver keeps such a disk (one whose first sector does not begin with the
  boot block signature `LK`) from the ROM and presents it once the system is running,
  so it mounts with the Desktop. The ROM runs the boot blocks of a disk that has them
  (seen from drive 1 on the Classic and drive 2 on the Quadra, using a boot block that
  only loops; no real startup floppy has been tried). Formatting from Mac OS succeeds without
  touching the image; low-level copy modes of Disk Copy are not supported.
- Reading a physical disc has been tested against a disk image attached as a raw
  device, not against an optical drive.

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
| 1 | Execution halted with a diagnostic (registers and recent PCs are printed). On the Quadra 700 a guest's illegal-instruction, line F and address-error exceptions go to the guest instead. |
| 2 | Bad arguments, or the ROM, disk image or snapshot could not be loaded/saved. |

In `--display` mode the status is 0 when the window's run loop returns.

## Diagnostic environment variables (Quadra headless)

| Variable | Effect |
|---|---|
| `MACCLASSIC_FAULT_TRACE=1` | Print every bus error, with recent PCs and registers. |
| `MACCLASSIC_SCSI_TRACE=1` | Log NCR 53C96 register traffic. |
| `MACCLASSIC_RAM_DUMP=<file>` | Write guest RAM to a file when the run ends. |
| `MACCLASSIC_WATCH=<lo>-<hi>` | Hex address range; print the first 40 instructions executed in it and a total count. |
