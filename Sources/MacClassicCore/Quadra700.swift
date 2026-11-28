import Foundation
import CryptoKit
import M68K

/// Quadra 700 bring-up harness, not yet a bootable machine.
/// CPU implementation stays in M68K; physical mapping stays here.
public struct Quadra700 {
    /// The MC68040 core supplies no cycle counts; VIAs (C7M/10 = 783.36 kHz) against a
    /// 25 MHz CPU are approximated as one VIA tick per this many instructions.
    public static let instructionsPerVIATick = 4
    /// Approximate 60 Hz frame at 25 MHz assuming ~2 clocks per instruction.
    public static let instructionsPerFrame: UInt64 = 200_000
    public var cpu = MC68040()
    public var bus: Quadra700Bus
    public private(set) var executedInstructions: UInt64 = 0

    public init(rom: [UInt8], monitor: DAFB.Monitor = .hiRes640x480) throws {
        bus = try Quadra700Bus(rom: Self.prepareROM(rom, monitor: monitor))
        bus.video.monitor = monitor
        try reset()
    }

    /// Opt-in emulator extension: reduce the color two-page PixMaps to 1024x768.
    /// Keep the original timing (and the 1-8 bit row strides); DAFB exposes the smaller
    /// visible raster. `addMillionsMode` adds thousands and millions using the extended VRAM.
    /// Only the verified 420DBFF3 ROM is supported, and the caller's ROM is never modified.
    static func prepareROM(_ original: [UInt8], monitor: DAFB.Monitor) throws -> [UInt8] {
        guard monitor == .rgb1024x768 else { return original }
        let digest = SHA256.hash(data: Data(original)).map { String(format: "%02x", $0) }.joined()
        guard digest == "c2093476e9c9a7d76973910a91fbfba23ca71163b84eb2623adf8608a6b03ed2" else {
            throw Quadra700BusError.unsupportedVideoROM
        }
        var patched = original
        // Color two-page vpBounds for the 1, 2 (thousands, below), 4, 8 and 16-bit (millions) VPBlocks.
        for offset in [0xF91BA, 0xF974C, 0xF9C82, 0xFA0FE, 0xFA356] {
            patched[offset + 4] = 3
            patched[offset + 5] = 0
            patched[offset + 6] = 4
            patched[offset + 7] = 0
        }
        addMillionsMode(&patched)
        // Recalculate the declaration ROM's rotate-and-add CRC (CRC bytes are skipped).
        var crc: UInt32 = 0
        for offset in 0xF58F0..<patched.count {
            crc = (crc << 1) | (crc >> 31)
            if !(0xFFFF4..<0xFFFF8).contains(offset) { crc &+= UInt32(patched[offset]) }
        }
        for byte in 0..<4 { patched[0xFFFF4 + byte] = UInt8(truncatingIfNeeded: crc >> (24 - byte * 8)) }
        // Preserve the whole-ROM additive checksum/ID using verified zero padding
        // outside the declaration ROM, so the two checksums do not interfere. The added
        // mode changes the sum by more than one word can hold, so spread the correction
        // over consecutive padding words ($98920–$9893F, verified zero).
        let sum = stride(from: 4, to: patched.count, by: 2).reduce(UInt32(0)) {
            $0 &+ (UInt32(patched[$1]) << 8 | UInt32(patched[$1 + 1]))
        }
        var correction = 0x420DBFF3 &- sum
        var offset = 0x98920
        while correction > 0 {
            let word = min(correction, 0xFFFF)
            patched[offset] = UInt8(word >> 8)
            patched[offset + 1] = UInt8(truncatingIfNeeded: word)
            correction -= word
            offset += 2
        }
        precondition(offset <= 0x98940)
        return patched
    }

    /// Turns the 2 MB color two-page sResource (ID 239) into 1, 4, 8, 16 and 32-bit modes,
    /// dropping 4 colors (2-bit) so thousands and millions both fit in the five existing
    /// mode slots (a sixth would need relocation, which breaks the whole-ROM checksum).
    /// Millions is backed by the emulator's 4 MB VRAM: the 16-bit VPBlock ($FA34C, used only
    /// by mode list $FA33C) takes base 0, 4096-byte rows, 32-bit pixels and 8-bit components,
    /// and MinorLength ($F6ECE, used only by ID 239) grows to 3 MB. Thousands moves to the
    /// freed 2-bit mode list ($F9488) with a copy of the stock 16-bit VPBlock.
    static func addMillionsMode(_ rom: inout [UInt8]) {
        func point(_ entry: Int, at target: Int) {
            for byte in 1...3 { rom[entry + byte] = UInt8(truncatingIfNeeded: (target - entry) >> (24 - byte * 8)) }
        }
        // Thousands: stock 16-bit VPBlock (bounds already 1024x768) into the 2-bit slot's
        // VPBlock ($F9742), and that mode list's device type ($F9490) becomes direct (2).
        rom.replaceSubrange(0xF9742..<0xF9742 + 0x32, with: Array(rom[0xFA34C..<0xFA34C + 0x32]))
        rom[0xF9493] = 2
        // Like millions, start at the 8-bit mode's base: VPBlock base offset 0 (stock -$400)
        // with 2048-byte rows (stock 2304), so the guest and DAFB agree on the first pixel.
        rom.replaceSubrange(0xF9742 + 4..<0xF9742 + 10, with: [0, 0, 0, 0, 0x08, 0x00])
        // ID 239 modes $81, $82, $83 -> the 4-bit, 8-bit and new 16-bit mode lists.
        point(0xF6850, at: 0xF99BE)
        point(0xF6854, at: 0xF9EC4)
        point(0xF6858, at: 0xF9488)
        let block = 0xFA34C
        rom.replaceSubrange(block + 4..<block + 10, with: [0, 0, 0, 0, 0x10, 0x00]) // base, rowBytes
        rom.replaceSubrange(block + 0x24..<block + 0x26, with: [0, 32])             // pixelSize
        rom.replaceSubrange(block + 0x28..<block + 0x2A, with: [0, 8])              // cmpSize
        rom.replaceSubrange(0xF6ECE..<0xF6ED2, with: [0x00, 0x30, 0x00, 0x00])
        // The Quadra 700 boots with the 1 MB-style ID 207 (no mode $84); point its slot
        // directory entry ($F59C0) at ID 239's list ($F6828) so the new modes are offered.
        rom.replaceSubrange(0xF59C1..<0xF59C4, with: [0x00, 0x0E, 0x68])
        // The DAFB driver programs the hardware from the per-sResource table that the $7E
        // directory ($F75DC) names by sResource ID: point ID 207's entry ($F7618) at ID 239's
        // five-mode table ($F7BD0). Its 72-byte blocks (from $F7BE8, one per mode) shift
        // down to follow the modes (4, 8, 16-bit), and the fifth ($F7D08: DAFB base,
        // stride, ..., trailing base offset) gets the 8-bit mode's base and 4096-byte rows.
        rom.replaceSubrange(0xF7619..<0xF761C, with: [0x00, 0x05, 0xB8])
        rom.replaceSubrange(0xF7C30..<0xF7C30 + 3 * 72, with: Array(rom[0xF7C78..<0xF7C78 + 3 * 72]))
        // Thousands block ($F7CC0, the stock 16-bit one): 8-bit base 7, 2048-byte rows, offset 0.
        rom.replaceSubrange(0xF7CC0..<0xF7CC6, with: [0x00, 0x07, 0x00, 0x00, 0x02, 0x00])
        rom.replaceSubrange(0xF7D04..<0xF7D08, with: [0, 0, 0, 0])
        rom.replaceSubrange(0xF7D08..<0xF7D0E, with: [0x00, 0x07, 0x00, 0x00, 0x04, 0x00])
        rom.replaceSubrange(0xF7D4C..<0xF7D50, with: [0, 0, 0, 0])
        // Pixel bus control ($F7D38): 24-bit $DC (as 4-bit $D0, 8-bit $D8) instead of the
        // 16-bit mode's $BE, which DAFB decodes as x555 for this monitor.
        rom[0xF7D39] = 0xDC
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
        if executedInstructions % UInt64(Self.instructionsPerVIATick) == 0 { bus.tickVIAs() }
        if executedInstructions % Self.instructionsPerFrame == 0 { bus.frameTick() }
        let level = bus.via2.interruptRequested ? 2 : bus.via1.interruptRequested ? 1 : 0
        if level != 0 { try cpu.interrupt(level: level, memory: &bus) }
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
    /// SONIC at $5000A000; its interrupt drives VIA2 PA0 active low.
    public var ethernet = SONIC()
    private var rtc = RTCParameterRAM()

    public init(rom: [UInt8]) throws {
        guard rom.count == Self.romSize else { throw Quadra700BusError.invalidROMSize(rom.count) }
        self.rom = rom
        ram = [UInt8](repeating: 0, count: Self.ramSize)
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
        easc.advance(instructions: Quadra700.instructionsPerVIATick)
        updateSoundInterrupt()
    }

    /// Register select is A9–A12 (MAME offset >> 8 on a 16-bit bus).
    static func viaRegister(_ address: UInt32) -> VIA6522.Register {
        VIA6522.Register(rawValue: Int((address >> 9) & 0x0F))!
    }

    private mutating func readIO(at address: UInt32) throws -> UInt8 {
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
            video.write(value, to: Int(address - DAFB.registerBase))
            updateVideoInterrupt()
            return true
        }
        return false
    }

    /// Called once per emulated frame: VIA1 CA1 receives the 60.15 Hz tick through VIA2 PB7
    /// in MAME; here VIA1 CA1 is pulsed directly and DAFB raises its VBL interrupt.
    public mutating func frameTick() {
        via1.setLine(.ca1, high: false)
        via1.setLine(.ca1, high: true)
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

    public mutating func readByte(at address: UInt32) throws -> UInt8 {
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
        if Self.ioRange.contains(address) && address & 0x3_FFFF < 0x4000 && address < 0x5100_0000 {
            let value = UInt16(try readByte(at: address))
            return value << 8 | value
        }
        let high = try readByte(at: address)
        return UInt16(high) << 8 | UInt16(try readByte(at: address &+ 1))
    }

    public mutating func readLong(at address: UInt32) throws -> UInt32 {
        let high = try readWord(at: address)
        return UInt32(high) << 16 | UInt32(try readWord(at: address &+ 2))
    }

    public mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        if Self.ioRange.contains(address) && address & 0x3_FFFF < 0x4000 && address < 0x5100_0000 {
            return try writeByte(UInt8(truncatingIfNeeded: value), at: address)
        }
        try writeByte(UInt8(value >> 8), at: address)
        try writeByte(UInt8(truncatingIfNeeded: value), at: address &+ 1)
    }

    public mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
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
