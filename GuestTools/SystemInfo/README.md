# System Info (68K)

## Run the updated version

1. Shut down the guest normally and quit the old emulator when convenient.
2. Use the rebuilt `.build/MacClassic.app` in this repository. The new guest
   stopwatch requires this updated emulator; existing running processes do not
   acquire the change automatically.
3. Drag `GuestTools/SystemInfo/System Info` into the guest using Desktop Import.
   Remove/rename the old guest copy first, since Desktop Import does not overwrite.
   Alternatively insert `System Info.img` after boot and copy/open the utility.
4. Open System Info. It measures automatically, taking about two real seconds.
   Toggle Turbo and click **Measure Speed** again to compare.

The native file is a classic resource-fork application, not a modern `.app`.
Git does not preserve its resource fork. The tracked HFS floppy image does;
rebuild to regenerate the native file.

## What the MHz number means

**68000-equivalent MHz** is a narrow integer-loop benchmark, not the emulated
CPU's physical clock, host CPU frequency, or native 68040-equivalent MHz.
Every CPU uses the same 68000 baseline, including the 68040. It is not a general
application-performance rating or a real-hardware calibration.

The kernel runs 4096 ADDQ.L/DBRA iterations. Motorola's MC68000 User's Manual,
Ninth Edition, tables 8-5 and 8-9, specifies 8 clocks for ADDQ.L to Dn, 10 for
a taken DBRA and 14 for its expired counter. Thus each kernel represents
73,732 reference clocks. Reference clocks divided by elapsed host microseconds
gives equivalent MHz. Loop setup, OS interrupts, SCSI timing calls and host
scheduling are included in elapsed time but not reference work, lowering the
score. Results vary with host load.

Implementation: `Tools/SystemInfo.c`, `benchmark`, `hostMicros`, `loop4096`.
The read-only SCSI command C3 returns `MCLK` plus a big-endian wrapping 32-bit
host monotonic microsecond counter (`Sources/MacClassicCore/SCSIDisk.swift`).
The guest checks the disk's standard INQUIRY identity before using the vendor
command. It requires a MacClassic disk at SCSI ID 0. A missing timer reports
that MacClassic needs updating; it does not silently use accelerated guest ticks.
The counter wraps after about 71 minutes; unsigned subtraction handles a wrap
within a measurement. Guest disks are not written by the benchmark.

CPU, FPU, MMU, RAM, System version, machine ID and addressing remain OS-reported.
Refresh Info refreshes them and remeasures. A successful measurement replaces
the old unavailable clock row with the measured score.

## Validation

- Compiled with `-m68000`, no unresolved symbols or writable globals; resource
  fork, Finder metadata and HFS image round-trip checks pass.
- Two headless host-clock tests pass, covering elapsed host time without guest
  execution, unchanged disk bytes/import state, read-only disks and malformed CDBs.
- Headless Classic/System 7.5.5 execution displayed **7.64 MHz** when paced at
  7,833,600 emulated clocks/second and **231.32 MHz** in an unpaced run.
- Headless Quadra/System 7.5.5 reached the timer and displayed approximately
  **173.7 MHz** paced and **630.8 MHz** unpaced. An unrelated shutdown-warning
  dialog obscured part of that fixture's display; only the visible score prefix
  was read. These are 68000-equivalent scores, not native 040 MHz.
- These checks used temporary disk copies and direct headless machine runners,
  not host GUI windows. No existing guest disk was modified. The actual GUI
  Turbo-toggle interaction and physical 020/030 hardware remain untested.

## Build

Use a Python environment with `machfs`/`macresources` to run
`Tools/build_system_info.py`. Requires `m68k-elf-gcc` and its binutils.
`python3 Tools/build_app.py` builds and signs the updated host app without
launching it. System 7+ is required; the executable uses the 68000 instruction
set and reports the 68000/010/020/030/040 families.
