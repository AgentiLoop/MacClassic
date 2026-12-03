# System Info (68K)

## Install this revision

Use the rebuilt `.build/MacClassic.app` and replace the guest's old System Info
with `GuestTools/SystemInfo/System Info`. Shut down the guest normally before
quitting/relaunching the emulator. A running old emulator cannot answer the new
configured-clock query. Desktop Import does not overwrite an existing file;
rename/remove the old guest copy first. Alternatively insert `System Info.img`
after boot and copy the application from it.

The native classic application has its executable in a resource fork. Git does
not preserve that fork; the tracked HFS image does. Rebuild to regenerate the
native file.

## Clock versus benchmark

**Clock** reports the emulator's configured CPU frequency, not a benchmark score:

| Machine configuration | Configured clock |
| --- | --- |
| Classic | 7.8336 MHz (displayed to three decimal places) |
| Classic II | 16 MHz |
| Quadra 700, stock 68040 | 25 MHz |
| Quadra 700, Sonnet QuadDoubler | 50 MHz |

The machine supplies this value when attaching a disk; it is refreshed when
media moves to another machine/processor configuration. The read-only SCSI C4
query returns `MCPU` plus a big-endian 32-bit Hz value. A disk without machine
metadata returns zero. The guest verifies the MacClassic disk identity before
issuing vendor commands and falls back to OS clock selectors if unavailable.
It does not infer the clock just from the guest's machine ID.

**Benchmark** reports thousands of ADDQ/DBRA loop iterations per real second
(Kloops/sec). The C3 host monotonic stopwatch is independent of accelerated guest
ticks. Turbo affects measured throughput but does not change the configured CPU
clock. No benchmark result is presented as 68000-equivalent or native 040 MHz.
Measurement no longer overwrites the Clock row. It runs at startup and with
Measure Speed or Refresh Info. This narrow loop is not a general application
performance score.

CPU, FPU, MMU, RAM, System version, machine ID and addressing are OS-reported.

## Verification

- Release emulator build and 68000 guest compilation succeeded.
- Native resource fork/Finder metadata and HFS packaging checks passed.
- Two targeted tests passed: wire format/malformed requests/read-only behavior,
  and actual machine construction for Classic, Classic II, stock Quadra and
  Sonnet, including media transitions between the two Quadra configurations.
- Headless stock-Quadra rendering showed the start of `Clock: 25 ...`, but an
  unrelated guest shutdown-warning dialog obscured the rest. Full guest display
  verification did not pass; the Sonnet headless fixture did not reach the
  benchmark within the bounded run. These are not claimed as passing UI tests.
- No host test windows were opened and existing guest images were not modified.

## Build

Run `Tools/build_system_info.py` with Python containing `machfs`/`macresources`;
requires `m68k-elf-gcc` and binutils. Run `python3 Tools/build_app.py` to build and
sign the emulator without launching it. The guest uses the 68000 instruction
set and System 7+ interfaces.
