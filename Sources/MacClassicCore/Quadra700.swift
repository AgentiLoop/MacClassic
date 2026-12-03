import Foundation
import CryptoKit
import M68K

/// Quadra 700 bring-up harness, not yet a bootable machine.
/// CPU implementation stays in M68K; physical mapping stays here.
public struct Quadra700 {
    /// The MC68040 core supplies no cycle counts, so guest time is counted in instructions:
    /// 25 to each VIA E clock (C7M/10 = 783.36 kHz), which makes 19,584,000 an emulated
    /// second. Published ratings for the 25 MHz MC68040 start at 20 million instructions
    /// per second. SWIM, ADB, SCC and EASC advance with the VIAs.
    public static let instructionsPerVIATick = 25
    public static let instructionsPerSecond = instructionsPerVIATick * 783_360
    /// A 60 Hz frame.
    public static let instructionsPerFrame = UInt64(instructionsPerSecond / 60)
    public var cpu = MC68040()
    public var bus: Quadra700Bus
    public private(set) var executedInstructions: UInt64 = 0

    public enum MaximumColors: Sendable {
        case thousands, millions
    }

    /// The processor in the socket. A Sonnet QuadDoubler is an MC68040 clocked at 50 MHz
    /// on the logic board's 25 MHz bus. With no cycle counts to go by it is modelled as
    /// twice the instructions in the same emulated time, memory and device accesses
    /// included, so it is the upper bound of what the card gave. The VIAs, video, sound
    /// and the clock keep their own rates.
    public enum Processor: Sendable {
        case mc68040, quadDoubler
        public var speedMultiplier: Int { self == .quadDoubler ? 2 : 1 }
    }
    public let processor: Processor
    /// `instructionsPerVIATick` and `instructionsPerFrame` for the processor fitted.
    private let tickInstructions: UInt64
    private let frameInstructions: UInt64

    public init(rom: [UInt8], monitor: DAFB.Monitor = .hiRes640x480,
                maximumColors: MaximumColors = .millions, processor: Processor = .mc68040) throws {
        var prepared = try Self.prepareROM(rom, monitor: monitor, maximumColors: maximumColors)
        // Floppy images go through a replacement .Sony driver and `FloppyPort`; a ROM
        // without a .Sony resource is left alone and has no floppy drive.
        let floppy = FloppyDriver.install(in: &prepared)
        bus = try Quadra700Bus(rom: prepared)
        bus.hasFloppyDrive = floppy
        bus.video.monitor = monitor
        self.processor = processor
        tickInstructions = UInt64(Self.instructionsPerVIATick * processor.speedMultiplier)
        frameInstructions = Self.instructionsPerFrame * UInt64(processor.speedMultiplier)
        // A crash of the guest is the guest's to report: an unassigned opcode and an
        // instruction at an odd address take their exceptions, as on the hardware, and
        // the system shows its error alert. They do not halt the emulator.
        cpu.stopsOnIllegalInstruction = false
        cpu.stopsOnAddressError = false
        try reset()
    }

    /// Opt-in emulator extension: reduce the color two-page PixMaps to 1024x768.
    /// Keep indexed modes in their stock slots; the final slot is thousands OR millions.
    /// Only the verified 420DBFF3 ROM is supported, and the caller's ROM is never modified.
    static func prepareROM(_ original: [UInt8], monitor: DAFB.Monitor,
                           maximumColors: MaximumColors = .millions) throws -> [UInt8] {
        guard monitor == .rgb1024x768 else { return original }
        let digest = SHA256.hash(data: Data(original)).map { String(format: "%02x", $0) }.joined()
        guard digest == "c2093476e9c9a7d76973910a91fbfba23ca71163b84eb2623adf8608a6b03ed2" else {
            throw Quadra700BusError.unsupportedVideoROM
        }
        var patched = original
        for offset in [0xF91BA, 0xF974C, 0xF9C82, 0xFA0FE, 0xFA356] {
            patched[offset + 4] = 3
            patched[offset + 5] = 0
            patched[offset + 6] = 4
            patched[offset + 7] = 0
        }
        configureDirectColorMode(&patched, maximumColors: maximumColors)
        // Recalculate the declaration ROM's rotate-and-add CRC (CRC bytes are skipped).
        var crc: UInt32 = 0
        for offset in 0xF58F0..<patched.count {
            crc = (crc << 1) | (crc >> 31)
            if !(0xFFFF4..<0xFFFF8).contains(offset) { crc &+= UInt32(patched[offset]) }
        }
        for byte in 0..<4 { patched[0xFFFF4 + byte] = UInt8(truncatingIfNeeded: crc >> (24 - byte * 8)) }
        let sum = stride(from: 4, to: patched.count, by: 2).reduce(UInt32(0)) {
            $0 &+ (UInt32(patched[$1]) << 8 | UInt32(patched[$1 + 1]))
        }
        var correction = 0x420DBFF3 &- sum
        // Bound the correction before writing into verified zero padding.
        precondition(correction <= 16 * 0xFFFF)
        var offset = 0x98920
        while correction > 0 {
            let word = min(correction, 0xFFFF)
            patched[offset] = UInt8(word >> 8)
            patched[offset + 1] = UInt8(truncatingIfNeeded: word)
            correction -= word
            offset += 2
        }
        return patched
    }

    /// Preserve stock mode IDs for the System's indexed-palette programming. The fifth
    /// mode is the selected direct depth, rather than shifting 4/8-bit modes down a slot.
    static func configureDirectColorMode(_ rom: inout [UInt8], maximumColors: MaximumColors) {
        let millions = maximumColors == .millions
        let block = 0xFA34C
        rom.replaceSubrange(block + 4..<block + 10, with: [0, 0, 0, 0, millions ? 0x10 : 0x08, 0x00])
        rom.replaceSubrange(block + 0x24..<block + 0x26, with: [0, millions ? 32 : 16])
        rom.replaceSubrange(block + 0x28..<block + 0x2A, with: [0, millions ? 8 : 5])
        rom.replaceSubrange(0xF6ECE..<0xF6ED2, with: [0x00, 0x30, 0x00, 0x00])
        // ID 207 uses ID 239's five-mode resource and matching hardware table.
        rom.replaceSubrange(0xF59C1..<0xF59C4, with: [0x00, 0x0E, 0x68])
        rom.replaceSubrange(0xF7619..<0xF761C, with: [0x00, 0x05, 0xB8])
        rom.replaceSubrange(0xF7D08..<0xF7D0E, with: [0x00, 0x07, 0x00, 0x00, millions ? 0x04 : 0x02, 0x00])
        rom.replaceSubrange(0xF7D4C..<0xF7D50, with: [0, 0, 0, 0])
        rom[0xF7D39] = millions ? 0xDC : 0xBE
    }


    public mutating func reset() throws {
        bus.restoreROMOverlay()
        bus.resetDevices()
        try cpu.reset(memory: &bus)
        executedInstructions = 0
    }

    /// Executes one instruction (or idles while stopped), advances the devices and presents
    /// the highest pending autovector level: SCC 4, VIA2 2, VIA1 1 (MAME field_interrupts).
    public mutating func step() throws {
        try cpu.step(memory: &bus)
        executedInstructions &+= 1
        if executedInstructions % tickInstructions == 0 { bus.tickVIAs() }
        if executedInstructions % frameInstructions == 0 { bus.frameTick() }
        let level = bus.interruptLevel
        if level != 0 { try cpu.interrupt(level: level, memory: &bus) }
    }

    /// Executes a bounded slice while retaining exclusive access to the machine. The same
    /// as that many `step` calls: the CPU runs in batches that end at the next device
    /// tick, or early when an instruction touched a device or changed the interrupt mask,
    /// the only things that can change which interrupt is presented.
    public mutating func run(instructions: Int) throws {
        var remaining = instructions
        let perTick = tickInstructions
        while remaining > 0 {
            let untilTick = perTick - executedInstructions % perTick
            let untilFrame = frameInstructions - executedInstructions % frameInstructions
            var done = 0
            bus.needsAttention = false
            defer { executedInstructions &+= UInt64(done) }
            try cpu.run(memory: &bus, instructions: Int(min(UInt64(remaining), untilTick, untilFrame)), executed: &done)
            remaining -= done
            let now = executedInstructions &+ UInt64(done)
            if now % perTick == 0 { bus.tickVIAs() }
            if now % frameInstructions == 0 { bus.frameTick() }
            let level = bus.interruptLevel
            if level != 0 { try cpu.interrupt(level: level, memory: &bus) }
        }
    }
}

public enum Quadra700BusError: Error, Equatable {
    case invalidROMSize(Int)
    case unsupportedVideoROM
    case unmappedRead(UInt32)
    case unmappedWrite(UInt32, UInt8)
    /// A known Quadra 700 device that this bring-up bus does not emulate yet.
    case unimplementedDevice(String, UInt32)
}

/// RAM/ROM and on-board I/O decode.
/// Reference: MAME src/mame/apple/macquadra700.cpp (spike_state::quadra700_map, via_r/w,
/// via2_r/w, via_in_a/b, via2_in_a/b, ethernet_mac_r, rom_switch_r, machine_reset),
/// retrieved from mamedev/mame master on November 28, 2026; not hardware-verified.
/// ROM reads at $40000000–$4FFFFFFF release the low-memory overlay.
/// 36 MiB models 4 MiB onboard plus four 8 MiB SIMMs; addresses are not truncated.
/// RAM outside the 1 MiB overlay is available from reset as a bring-up policy.
/// I/O at $50000000–$50FFFFFF ignores A18–A23 (MAME mirror $00FC0000). Like MAME's
/// default unmapped behaviour, other I/O-space addresses read 0 and ignore writes;
/// bus-error signalling is not modelled. Writes to ROM are ignored.
public struct Quadra700Bus: M68KBus {
    public static let ramSize = bankASize + bankBSize
    /// MACCLASSIC_FAULT_TRACE=1 prints every bus error (bring-up diagnostic).
    static let traceFaults = ProcessInfo.processInfo.environment["MACCLASSIC_FAULT_TRACE"] != nil
    /// Number of bus errors signalled so far (diagnostic).
    public private(set) var faultCount = 0
    /// Set by every device access (anything but RAM, ROM and VRAM): see `M68KBus`.
    public var needsAttention = false
    /// Bank A: 4 MiB soldered. Bank B: four 8 MiB SIMMs. Each bank decodes a 64 MiB
    /// window (Quadra 900 Developer Note: "Each bank of main RAM occupies 64 MB of
    /// physical address space") and, as an assumption, repeats its contents across it.
    /// The MCU at $5000E000 then makes the banks contiguous; see `MemoryControlUnit`.
    public static let bankASize = 4 * 1024 * 1024
    public static let bankBSize = 32 * 1024 * 1024
    public static let bankWindow: UInt32 = 0x0400_0000
    public static let romSize = 1024 * 1024
    public static let ioRange: Range<UInt32> = 0x5000_0000..<0x6000_0000
    /// Apple OUI 00:05:02 followed by an arbitrary, fixed station address.
    public static let ethernetAddress: [UInt8] = [0x00, 0x05, 0x02, 0x12, 0x34, 0x56]
    public private(set) var ram: [UInt8]
    public let rom: [UInt8]
    public private(set) var overlayEnabled = true
    /// VIA1: PA reads $C0 | diagnostic-mode-disabled bit; PB3 high = no ADB interrupt;
    /// PB0–PB2 RTC data/clock/enable as on the Classic.
    public var via1 = VIA6522()
    /// VIA2: PA $80 | NuBus slot IRQs (none pending, active low), PB $CF (no NuBus error).
    public var via2 = VIA6522()
    public var adb = ADBTransceiver()
    public var easc = EASC()
    public var mcu = MemoryControlUnit()
    /// Z85C30 at $5000C000: A1 selects channel (0 = B), A2 data (MAME dc_ab_r/w on D8–D15).
    public var scc = SCC8530(permissive: true)
    /// SWIM at $5001E000, register = A9–A12 on D8–D15 (MAME swim_r/w); no drive attached.
    public var swim = SWIM()
    /// NCR 53C96 at $5000F000 (register = A4–A7), pseudo-DMA at $5000F100; IRQ drives
    /// VIA2 CB2 active low (MAME macqd700/dafb turboscsi).
    public var scsi = NCR53C96()
    public var video = DAFB()
    /// The floppy drives behind the replacement .Sony driver: drive 1 at $50F38000 and
    /// drive 2 at $50F38020. A real Quadra 700 has one drive and no port for another.
    public var floppies = [FloppyPort](repeating: FloppyPort(), count: FloppyPort.driveCount)
    /// Whether the ROM carries the driver that uses `floppies`.
    public internal(set) var hasFloppyDrive = false
    /// SONIC at $5000A000; its interrupt drives VIA2 PA0 active low.
    public var ethernet = SONIC()
    var rtc = RTCParameterRAM()
    /// VIA2 PB2 is the active-low soft-power output used by the shutdown ROM path.
    public var powerOffRequested: Bool { via2.directionB & 4 != 0 && via2.outputB & 4 == 0 }
    private var rtcFrames = 0
    private var rtcClockHigh = true
    /// The highest autovector level requested: SCC 4, VIA2 2, VIA1 1.
    var interruptLevel: Int { scc.interruptRequested ? 4 : via2.interruptRequested ? 2 : via1.interruptRequested ? 1 : 0 }

    public init(rom: [UInt8]) throws {
        guard rom.count == Self.romSize else { throw Quadra700BusError.invalidROMSize(rom.count) }
        self.rom = rom
        ram = [UInt8](repeating: 0, count: Self.ramSize)
        // Mac OS keeps local time in seconds since January 1, 1904.
        let now = Date()
        rtc.seconds = UInt32(truncatingIfNeeded: Int(now.timeIntervalSince1970) + 2_082_844_800
                             + TimeZone.current.secondsFromGMT(for: now))
        // PRAM is not kept between launches, and from blank PRAM the ROM starts System 7
        // in 24-bit mode, which can use only 8 MiB of the 36 MiB installed. Start as if
        // 32-Bit Addressing had been turned on in the Memory control panel: the 'NuMc'
        // signature that stops the ROM clearing extended PRAM, the six bytes this ROM
        // itself writes at $76 on blank PRAM (without them it finds no startup device),
        // and memory flags $05 at $8A (the value Basilisk II's emul_op.cpp forces for
        // "32bit mode is always enabled"). The ROM still fills in the original 20 bytes.
        for (address, bytes): (Int, [UInt8]) in [(0x0C, Array("NuMc".utf8)),
                                                 (0x76, [0x00, 0x01, 0xFF, 0xFF, 0xFF, 0xDF]), (0x8A, [0x05])] {
            for (offset, byte) in bytes.enumerated() { rtc[pram: address + offset] = byte }
        }
        // An external CD-ROM drive, empty until a disc is inserted.
        scsi.cdrom = SCSICDROM()
        resetDevices()
    }

    /// Physical address to RAM array index: bank A first, then bank B.
    func ramIndex(_ address: UInt32) -> Int? {
        if mcu.contiguous { return address < UInt32(Self.ramSize) ? Int(address) : nil }
        if address < Self.bankWindow { return Int(address % UInt32(Self.bankASize)) }
        if address < 2 * Self.bankWindow { return Self.bankASize + Int((address - Self.bankWindow) % UInt32(Self.bankBSize)) }
        return nil
    }

    public mutating func restoreROMOverlay() {
        overlayEnabled = true
    }

    public mutating func tickVIAs() {
        via1.tick()
        via2.tick()
        swim.advance(10)
        adb.advance(10, via: &via1)
        scc.advance(10) // SCC timing is in Classic CPU clocks (C7M); one VIA tick = 10.
        // The sound chip's clock is the tick, whatever the processor fits into one.
        easc.advance(instructions: Quadra700.instructionsPerVIATick)
        updateSoundInterrupt()
    }

    /// Register select is A9–A12 (MAME offset >> 8 on a 16-bit bus).
    static func viaRegister(_ address: UInt32) -> VIA6522.Register {
        VIA6522.Register(rawValue: Int((address >> 9) & 0x0F))!
    }

    private mutating func readIO(at address: UInt32) throws -> UInt8 {
        needsAttention = true
        guard address < 0x5100_0000 else { return 0 }
        let offset = address & 0x3_FFFF
        switch offset {
        case 0x0000..<0x2000: return via1.read(Self.viaRegister(offset))
        case 0x2000..<0x4000: return via2.read(Self.viaRegister(offset))
        case 0x8000..<0x8008: return Self.macPROM(Int(offset & 7))
        case 0xE000..<0xF000: return mcu.read(Int(offset - 0xE000))
        case 0xA000..<0xB100: return ethernet.read(Int(offset - 0xA000))
        case 0xF000..<0xF100:
            defer { updateSCSIInterrupt() }
            return scsi.read(Int((offset >> 4) & 15))
        case 0xF100..<0xF102:
            defer { updateSCSIInterrupt() }
            return scsi.readDMA()
        case 0x1_E000..<0x2_0000: return address & 1 == 0 ? try swim.read(UInt8((offset >> 9) & 15)) : 0
        case FloppyPort.offset..<(FloppyPort.offset + FloppyPort.spacing * UInt32(FloppyPort.driveCount)):
            let register = offset - FloppyPort.offset
            return floppies[Int(register / FloppyPort.spacing)].read(Int(register % FloppyPort.spacing))
        case 0xC000..<0xE000:
            guard address & 1 == 0 else { return 0 }
            let channel: SCC8530.Channel = address & 2 == 0 ? .b : .a
            return address & 4 == 0 ? scc.readControl(channel: channel) : scc.readData(channel: channel)
        case 0x1_4000..<0x1_6000:
            defer { updateSoundInterrupt() }
            return easc.read(Int(offset - 0x1_4000))
        default:
            if let name = Self.unimplementedDevice(offset) { throw Quadra700BusError.unimplementedDevice(name, address) }
            return 0
        }
    }

    private mutating func writeIO(_ value: UInt8, at address: UInt32) throws {
        needsAttention = true
        guard address < 0x5100_0000 else { return }
        let offset = address & 0x3_FFFF
        switch offset {
        case 0x0000..<0x2000:
            let register = Self.viaRegister(offset)
            via1.write(value, to: register)
            if register == .orb || register == .ddrb {
                let pins = via1.outputB | ~via1.directionB
                rtc.drive(pins)
                via1.inputB = (via1.inputB & ~1) | rtc.data
                adb.select((pins >> 4) & 3)
                adb.driveStatus(via: &via1)
            }
        case 0x2000..<0x4000: via2.write(value, to: Self.viaRegister(offset))
        case 0x8000..<0x8008: break
        case 0xE000..<0xF000: mcu.write(value, to: Int(offset - 0xE000))
        case 0xA000..<0xB100:
            ethernet.write(value, to: Int(offset - 0xA000))
            via2.inputA = ethernet.interruptRequested ? via2.inputA & ~1 : via2.inputA | 1
        case 0xF000..<0xF100:
            try scsi.write(value, to: Int((offset >> 4) & 15))
            updateSCSIInterrupt()
        case 0xF100..<0xF102:
            try scsi.writeDMA(value)
            updateSCSIInterrupt()
        case 0x1_E000..<0x2_0000: if address & 1 == 0 { try swim.write(value, to: UInt8((offset >> 9) & 15)) }
        case FloppyPort.offset..<(FloppyPort.offset + FloppyPort.spacing * UInt32(FloppyPort.driveCount)):
            let register = offset - FloppyPort.offset
            floppies[Int(register / FloppyPort.spacing)].write(value, to: Int(register % FloppyPort.spacing))
        case 0xC000..<0xE000:
            guard address & 1 == 0 else { return }
            let channel: SCC8530.Channel = address & 2 == 0 ? .b : .a
            if address & 4 == 0 { try scc.writeControl(value, channel: channel) } else { try scc.writeData(value, channel: channel) }
        case 0x1_4000..<0x1_6000:
            easc.write(value, to: Int(offset - 0x1_4000))
            updateSoundInterrupt()
        default:
            if let name = Self.unimplementedDevice(offset) { throw Quadra700BusError.unimplementedDevice(name, address) }
        }
    }

    /// DAFB VRAM ($F9000000–$F91FFFFF) and registers ($F9800000–$F98003FF).
    private mutating func videoRead(_ address: UInt32) -> UInt8? {
        if address >= DAFB.vramBase && address < DAFB.vramBase + UInt32(video.vramCapacity) { return video.readVRAM(Int(address - DAFB.vramBase)) }
        if address >= DAFB.registerBase && address < DAFB.registerBase + 0x400 {
            needsAttention = true
            video.scsiDRQ[0] = scsi.dmaRequested
            defer { updateVideoInterrupt() }
            return video.read(Int(address - DAFB.registerBase))
        }
        return nil
    }

    private mutating func videoWrite(_ value: UInt8, _ address: UInt32) -> Bool {
        if address >= DAFB.vramBase && address < DAFB.vramBase + UInt32(video.vramCapacity) {
            video.writeVRAM(value, at: Int(address - DAFB.vramBase))
            return true
        }
        if address >= DAFB.registerBase && address < DAFB.registerBase + 0x400 {
            needsAttention = true
            video.write(value, to: Int(address - DAFB.registerBase))
            updateVideoInterrupt()
            return true
        }
        return false
    }

    /// Called once per emulated frame: VIA1 CA1 receives the 60.15 Hz tick through VIA2 PB7
    /// in MAME; here VIA1 CA1 is pulsed directly and DAFB raises its VBL interrupt.
    /// The RTC's 1 Hz square wave drives VIA1 CA2 (MAME macquadra700 rtc cko_cb -> write_ca2),
    /// approximated as 60 frames per second; the seconds counter advances on each falling edge.
    public mutating func frameTick() {
        via1.setLine(.ca1, high: false)
        via1.setLine(.ca1, high: true)
        rtcFrames += 1
        if rtcFrames == 30 {
            rtcFrames = 0
            rtcClockHigh.toggle()
            if !rtcClockHigh { rtc.seconds &+= 1 }
            via1.setLine(.ca2, high: rtcClockHigh)
        }
        video.verticalBlank()
        updateVideoInterrupt()
    }

    /// DAFB is NuBus slot $E for interrupts: VIA2 PA6 low and CA1 falling edge while pending.
    private mutating func updateVideoInterrupt() {
        let pending = video.interruptRequested
        via2.inputA = pending ? via2.inputA & ~0x40 : via2.inputA | 0x40
        via2.setLine(.ca1, high: !pending)
    }

    private mutating func updateSoundInterrupt() {
        via2.setLine(.cb1, high: !easc.interruptRequested)
    }

    private mutating func updateSCSIInterrupt() {
        via2.setLine(.cb2, high: !scsi.interruptRequested)
    }

    static func unimplementedDevice(_ offset: UInt32) -> String? {
        switch offset {
        default: return nil
        }
    }

    /// MAME stores the PROM bit-reversed; byte 7 makes the XOR of bytes 0–5 and 7 equal $FF.
    static func macPROM(_ index: Int) -> UInt8 {
        func reversed(_ byte: UInt8) -> UInt8 {
            (0..<8).reduce(0) { $0 | ((byte >> $1) & 1) << (7 - $1) }
        }
        if index < 6 { return reversed(ethernetAddress[index]) }
        if index == 7 { return (0..<6).reduce(UInt8(0)) { $0 ^ reversed(ethernetAddress[$1]) } ^ 0xFF }
        return 0
    }

    /// RAM as the guest sees it once the banks are contiguous and the ROM overlay is off:
    /// the common case, answered without the full decode.
    @inline(__always) private func isPlainRAM(_ address: UInt32, size: Int) -> Bool {
        mcu.contiguous && (!overlayEnabled || address >= UInt32(Self.romSize)) && address <= UInt32(Self.ramSize - size)
    }

    public mutating func readByte(at address: UInt32) throws -> UInt8 {
        if isPlainRAM(address, size: 1) { return ram.withUnsafeBufferPointer { $0[Int(address)] } }
        if (0x4000_0000..<0x5000_0000).contains(address) {
            overlayEnabled = false
            return rom[Int(address & 0x000F_FFFF)]
        }
        if Self.ioRange.contains(address) { return try readIO(at: address) }
        if let value = videoRead(address) { return value }
        if overlayEnabled && address < UInt32(Self.romSize) { return rom[Int(address)] }
        if let index = ramIndex(address) { return ram[index] }
        // RAM space past the two banks reads 0 (MAME default for unmapped space).
        if address < 0x4000_0000 { return 0 }
        faultCount += 1
        if Self.traceFaults { print(String(format: "BUS ERROR read  $%08X", address)) }
        throw Quadra700BusFault(faultAddress: address, faultIsWrite: false)
    }

    public mutating func writeByte(_ value: UInt8, at address: UInt32) throws {
        if isPlainRAM(address, size: 1) {
            ram.withUnsafeMutableBufferPointer { $0[Int(address)] = value }
            return
        }
        if (0x4000_0000..<0x5000_0000).contains(address) { return }
        if Self.ioRange.contains(address) { return try writeIO(value, at: address) }
        if videoWrite(value, address) { return }
        if overlayEnabled && address < UInt32(Self.romSize) { return }
        if let index = ramIndex(address) {
            ram[index] = value
            return
        }
        if address < 0x4000_0000 { return }
        faultCount += 1
        if Self.traceFaults { print(String(format: "BUS ERROR write $%08X = %02X", address, value)) }
        throw Quadra700BusFault(faultAddress: address, faultIsWrite: true)
    }

    /// VIA word reads return the register on both lanes; a word write reaches it once.
    public mutating func readWord(at address: UInt32) throws -> UInt16 {
        if isPlainRAM(address, size: 2) {
            return ram.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: Int(address), as: UInt16.self) }.bigEndian
        }
        if (0x4000_0000..<0x5000_0000).contains(address), address & 0xFFFFF <= 0xFFFFE {
            overlayEnabled = false
            let i = Int(address & 0xFFFFF)
            return UInt16(rom[i]) << 8 | UInt16(rom[i + 1])
        }
        if Self.ioRange.contains(address) && address & 0x3_FFFF < 0x4000 && address < 0x5100_0000 {
            let value = UInt16(try readByte(at: address))
            return value << 8 | value
        }
        let high = try readByte(at: address)
        return UInt16(high) << 8 | UInt16(try readByte(at: address &+ 1))
    }

    public mutating func readLong(at address: UInt32) throws -> UInt32 {
        if isPlainRAM(address, size: 4) {
            return ram.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: Int(address), as: UInt32.self) }.bigEndian
        }
        if (0x4000_0000..<0x5000_0000).contains(address), address & 0xFFFFF <= 0xFFFFC {
            overlayEnabled = false
            let i = Int(address & 0xFFFFF)
            return UInt32(rom[i]) << 24 | UInt32(rom[i + 1]) << 16
                | UInt32(rom[i + 2]) << 8 | UInt32(rom[i + 3])
        }
        let high = try readWord(at: address)
        return UInt32(high) << 16 | UInt32(try readWord(at: address &+ 2))
    }

    public mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        if isPlainRAM(address, size: 2) {
            ram.withUnsafeMutableBytes { $0.storeBytes(of: value.bigEndian, toByteOffset: Int(address), as: UInt16.self) }
            return
        }
        if Self.ioRange.contains(address) && address & 0x3_FFFF < 0x4000 && address < 0x5100_0000 {
            return try writeByte(UInt8(truncatingIfNeeded: value), at: address)
        }
        try writeByte(UInt8(value >> 8), at: address)
        try writeByte(UInt8(truncatingIfNeeded: value), at: address &+ 1)
    }

    public mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        if isPlainRAM(address, size: 4) {
            ram.withUnsafeMutableBytes { $0.storeBytes(of: value.bigEndian, toByteOffset: Int(address), as: UInt32.self) }
            return
        }
        try writeWord(UInt16(value >> 16), at: address)
        try writeWord(UInt16(truncatingIfNeeded: value), at: address &+ 2)
    }

    /// CPU RESET reinitializes the VIAs, ADB and RTC serial state, not RAM or the CPU;
    /// board reset additionally restores the overlay in Quadra700.reset().
    public mutating func resetDevices() {
        adb.reset(via: &via1)
        via1.reset()
        via2.reset()
        easc.reset()
        mcu.reset()
        scc.reset()
        swim.reset()
        ethernet.reset()
        scsi.reset()
        for drive in floppies.indices { floppies[drive].reset() }
        via2.setLine(.ca1, high: true)
        rtc.resetSerial()
        via1.inputA = 0xC1
        via1.inputB = (via1.inputB & ~1) | rtc.data
        via2.inputA = 0xFF
        via2.inputB = 0xCF
        via2.setLine(.cb1, high: true)
        via2.setLine(.cb2, high: true)
    }
}

/// Bus error (/TEA): nothing answers, e.g. an empty NuBus slot. The 68040 takes an
/// access-error exception, which the ROM uses to probe slots.
public struct Quadra700BusFault: M68KAccessFault, Equatable {
    public let faultAddress: UInt32
    public let faultIsWrite: Bool
}
