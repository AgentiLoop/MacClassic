# MacClassic

A Macintosh Classic emulator in Swift, using the sibling `../M68K` package for
processor code. Macintosh-specific memory and devices stay in this repository.

## RTC/PRAM integration

`Sources/MacClassicCore/RTCParameterRAM.swift` implements 256 session-local
parameter bytes, legacy and extended serial addressing, and write protection.
`MacintoshBus.swift` connects PB0 data, PB1 clock and PB2 active-low chip select.
ORB and DDRB writes both update the effective pins; undriven pins are assumed high.
Reset cancels an incomplete transfer and clears serial output, but preserves the
parameter bytes, stored seconds and write-protection setting.

The seconds register starts at zero and can be read/written, but does not tick.
There is no host-clock synchronization or PRAM persistence across launches.
This is a serial PRAM subset, not a complete real-time clock.

Release tests with the local ROM enabled pass: 99 tests. RTC regressions exercise
all 256 parameter addresses, legacy aliases, write protection, transfer aborts,
DDR-generated clocks, VIA word writes, undriven chip select, ADB status isolation,
and reset during serial reads and writes (`RTCParameterRAMTests.swift`).

For current larger-display launch instructions and recorded boot verification,
see `EXPERIMENTAL_VIDEO.md`.

## Historical foundation milestone (not current feature status)

The sections below preserve an earlier development milestone. Its no-boot,
no-storage-transfer, no-input and no-audio statements and 67-test count are
historical, not a description of the current checkout. The old screenshot and
source-retrieval claims below were not reverified during the RTC integration.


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
- 6522 VIA at `$E80000–$EFFFFF` (`VIA6522.swift`): register select on A9–A12,
  upper data lane (word reads return the register in both bytes, word writes use
  the upper byte), ports with DDRs, IER/IFR, timer 1 one-shot and free-running,
  timer 2 one-shot, CA1/CA2/CB1/CB2 edge flags, and reset via the RESET
  instruction. It is ticked once per 10 CPU clocks, also while the CPU is
  stopped, and its IRQ is presented to the CPU at level 1. Timing follows MAME
  `6522via.cpp`: a timer flags N+2 ticks after its high-byte write.
  Port input PA is `$81`; PB3 is driven by ADB status (initially high), while
  RTC data still reads 0.
  External CB1 serial shifting supports MSB-first input on rising edges, rotating
  output on falling edges, and an SR interrupt every eight bits. SR accesses
  restart the external bit count; IFR acknowledgement does not. The output latch
  feeds the ADB transceiver. Disabled mode samples without an SR interrupt.
  Not modelled: internal shift clocks, timer 2 PB6
  pulse counting, PB7 timer output, CA2/CB2 handshake output modes, input latching
  and VIA bus wait states. External shifting follows MAME `6522via.cpp`
  `shift_in`, `shift_out`, `write_cb1` and SR read/write handlers.
- NCR53C80 no-target register subset at `$580000–$5FFFFF`: A4–A6 register
  selection, A9 pseudo-DMA aliases, upper-byte word transfers, reset and
  interrupt acknowledgement. VIA PB6 output-low enables SCSI IRQ at CPU level 2,
  ahead of VIA level 1. Input PB6 is treated as not enabling the gate.
  Arbitration, target/test/block-DMA modes, DMA starts and pseudo-DMA accesses
  report explicit unsupported-operation errors. No disk is attached and no
  successful data transfer is simulated.
- SWIM idle IWM-compatibility registers at `$D00000–$DFFFFF`: phase/drive
  switches, Q6/Q7 register selection, mode writes and reset. A9–A12 select the
  switch; word reads duplicate the byte and word writes use the lower byte,
  with one device access per word. No floppy drives are attached: the sense
  input is assumed high. Enhanced-mode unlock/exit, phase/setup registers, mode
  set/clear, 16-byte parameter RAM with a shared wrapping cursor, read aliases,
  empty-FIFO status and read-to-clear underrun errors are implemented.
  Enhanced drive-enable/selection bits latch without supplying disk data.
  IWM motor status and no-drive read polling are implemented, with immediate
  shutdown in mode bit 2 or delayed shutdown after 2,097,152 CPU clocks.
  Re-enabling cancels the delay; timing advances during instructions, STOP and IRQ entry.
  Active IWM writes, enhanced action-bit transfers and FIFO writes still report
  errors without mutation. No drive mechanics or disk data are modelled.
  Reset clears all local state, including the error latch (a model policy).
- Idle SCC8530 serial-controller registers: reads at `$900000–$9FFFFF` on the
  upper lane, writes at `$B00000–$BFFFFF` on the lower word lane. A1 selects
  channel B/A and A2 selects control/data. Includes the shared register pointer,
  read aliases, vector/status registers, channel/hardware reset masks and explicit
  errors for active receive/transmit, transfers, baud generation and loopback.
  Ports are disconnected; CTS/DCD are assumed unasserted. No serial clocks,
  incoming events or SCC interrupts are generated. Empty data reads return zero.
- Cycle-driven vertical blanking on VIA CA1: 352 CPU clocks per scanline,
  370 lines per frame (130,240 clocks), with the first 28 lines blanked.
  CA1 is low during blanking, following MAME `mac128.cpp` raster constants,
  `set_raw` and `vblank_w`. External reset assumes scanline zero and clears IFR;
  CPU RESET preserves raster phase. Timing advances during STOP and interrupt
  entry. Events are delivered at instruction boundaries; video rendering and
  bus-contention timing are not implemented.
- High-level empty-bus ADB transceiver (`ADBTransceiver.swift`), with PB5:PB4
  selecting command/data/idle, CB1/CB2 serial transfers and PB3 status. Commands
  and listen bytes complete through VIA shifting; an empty reply is `$FF` with
  PB3 low. No keyboard, mouse, service requests or single-wire bus are modelled.
  The empty-response convention follows mini vMac `src/ADBEMDEV.c`,
  `ADB_DoNewState`; wiring follows MAME `mac128.cpp` SE/Classic handlers.
  Delays are assumptions: 4,096 CPU clocks of turnaround plus 128 per bit,
  with both CB1 edges delivered together per bit at instruction boundaries.
  Undriven state pins are assumed pulled high. State changes replace an unfinished
  transfer; idle and either reset cancel it. This is not PIC firmware emulation
  or hardware-accurate timing. Transfers advance during STOP and interrupt entry.
- Sixty-five synthetic tests independent of any copyrighted ROM.

The initial memory-map/overlay policy follows the executable `ram_w_se` and
`macse_map` implementation in MAME's `src/mame/apple/mac128.cpp` (reviewed
2026-11-27). That file also contains a comment describing a different overlay
trigger (normal ROM access); hardware-accurate overlay decoding still needs
validation. SCSI decoding and IRQ priority were checked against `macse_scsi_r/w`,
`field_interrupts` and `mac_via_out_b_se`; pseudo-DMA aliases against
`src/mame/apple/macscsi.cpp`. SWIM idle behavior was checked against
`src/devices/machine/swim1.cpp` (`device_reset`, `read`, `iwm_control`,
`iwm_mode_w`); bus lanes against `mac_iwm_r/w`. This cycle retrieved MAME's
`swim1.cpp`: motor/status at 397–465 and half-clock conversion at 554–562;
`mac128.cpp`: Classic inherits SWIM at C7M*2 (1328–1343). The resulting
8,388,608 / 4 = 2,097,152 CPU-clock shutdown delay is a source-derived model,
not hardware validation. Earlier retrieval claims without visible results
are not verified provenance. Unsupported active operations
are intentionally rejected rather than implementing MAME's transfer engine.
SCC register selection, aliases
and reset masks follow `src/devices/machine/z80scc.cpp`; SCC ranges and lanes
follow `macse_map`, with channel/data selection from `dc_ab_r/w`. The current
tests verify the implemented subset, not full hardware parity.

## Verified on 2026-11-27

`swift test` passed all sixty-five tests (debug and release). Motor regressions
cover shutdown boundaries, re-enable, atomic rejection, bus lanes and advancement
during instructions, STOP and interrupt entry. Six enhanced
SWIM tests cover parameter wrap/rewind, aliases/masks, FIFO error acknowledgement,
no-drive enable/selection, atomic rejection with enable set, bus lanes and resets. Seven ADB tests
cover all 256 command bytes, completion boundaries, empty replies, listen data,
clock chunking, cancellation, bus lanes/DDRs, STOP wakeup and both reset paths.
Four raster and six VIA serial tests remain green.
The supplied
524288-byte ROM has SHA-1 `ccd10904ddc0fb6a1d216b2e9effd5ec6cf5a83d`. The
probe loaded PC `0040002A` and SSP `A49F9914`. Both debug and release probes
pass the previous SWIM motor boundary at `$435A80` and halt on SCSI
`arbitration` at PC `$0041A444` after 10,922,453 instructions and 137,132,896
CPU clocks (20,000,000-instruction budget). Overlay is off, SR is `$2004`,
VIA ACR `$0C`, IER `$07`, IFR `$00`. The emulator does not boot.

## Next work

Implement SCSI arbitration/selection reached at `$41A444`, then disk-target
transfers and image integration. Framebuffer rendering can proceed independently.
One-second interrupts on CA2, RTC and actual ADB keyboard/mouse devices
are still missing.
SCSI arbitration, transfers and disk targets remain unimplemented. The supplied
`IMG/macos755.img` is present but is not loaded, modified or committed by this
stage. Booting it requires storage support and the remaining machine devices.
Video, audio, storage images, input, real-time pacing and a macOS window are not
implemented. Address-map mirrors and bus timing also require hardware validation.
Do not put any of these Macintosh devices in the shared M68K package.
