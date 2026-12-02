# System Info (68K)

## Run it

Drag the **System Info** file in this folder into your running guest using Desktop
Import, then double-click it inside the guest. It is a classic application, not a
modern macOS `.app` bundle. Its data fork is empty: the executable is in its resource
fork, and its Finder type is `APPL`.

Alternatively insert **System Info.img** as a floppy after the guest has booted,
and open/copy System Info from that disk. The image preserves the resource fork
and Finder metadata and is the portable distribution artifact tracked in Git.
A plain file copy through Git or a filesystem that drops resource forks will not
preserve the native application; rebuild it or use the disk image instead.

## Information shown

- CPU: 68000, 68010, 68020, 68030 or 68040 family.
- OS-reported FPU and MMU, including no unit, external units and integrated units.
- Clock in MHz **only when the OS answers the clock selector**. Otherwise the app
  explicitly says `Not reported by this system`; it does not guess a stock model
  speed or claim to detect an accelerator's oscillator.
- Physical RAM, System version, Gestalt machine ID and 24/32-bit addressing.
- **Measure Speed** runs an integer ADDQ/DBRA loop for approximately 60 guest
  ticks and displays iterations per second. This is a comparison metric, not MHz.
  Emulated tick timing and CPU scheduling affect the result.
- **Refresh Info** queries the OS again; **Quit** closes the application.

Source: `Tools/SystemInfo.c:69–136` (information) and `:138–167` (measurement/UI).
Packaging and 68000 compiler flags: `Tools/build_system_info.py:28–106`.

## Compatibility and limitations

Built with `-m68000`, no floating-point instructions, no privileged MMU probes,
no writable globals, and one position-independent CODE segment. Intended for
System 7.0–Mac OS 8.1 on supported 68000–68040 Macs. System 6 is not supported.
The OS answers can be affected by patches/extensions; this is not a silicon
identification or FPU execution test, and it does not distinguish every EC/LC SKU.

Validated on an emulated Macintosh Classic with System 7.5.5 using a headless
fixture and OCR: 68000, no FPU, no MMU, 4096 KB, machine ID 17, 24-bit addressing.
That system did not provide a clock value. The display was rendered in memory;
no host emulator window was opened. The fixture temporarily used the utility as
the startup shell in a separate disk copy, not in an existing guest image.
68020/68030/68040 runtime execution and the speed button remain unverified.

## Rebuild on macOS

Requirements: `m68k-elf-gcc`, `m68k-elf-objcopy`, `m68k-elf-nm`,
`m68k-elf-objdump`, and a Python environment with `machfs` / `macresources`.
Run that Python interpreter with `Tools/build_system_info.py` from the repository
root. Optional `--output DIRECTORY` selects another output folder.

The script checks for unresolved symbols, writable globals, CODE-segment size,
resource records, native resource-fork/Finder metadata, and an HFS round trip.
It does not launch any UI or alter a guest disk.

Interface references: Apple's Universal Interfaces 3.4.1 Dialogs.r and Gestalt.h;
Toolbox calling conventions from autc04/multiversal's interface definitions.
