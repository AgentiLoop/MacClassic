import Foundation
import M68K

public enum MacintoshBusError: Error, Equatable {
    case invalidROMSize(Int)
    case unmappedRead(UInt32)
    case unmappedWrite(UInt32, UInt8)
    case unsupportedSCSIPseudoDMA(UInt32)
}

/// Initial 4 MiB Macintosh Classic bus. Unimplemented devices stop execution with
/// a host diagnostic rather than returning invented register values.
/// Historical references: MAME src/mame/apple/mac128.cpp (macse_map, ram_w_se,
/// mac_via_r, macse_scsi_r/w, dc_ab_r/w) and macscsi.cpp pseudo-DMA wrappers.
/// These reference names preserve implementation provenance, not a pinned source
/// comparison or hardware validation; no source revision is recorded.
public struct MacintoshBus: M68KBus {
    public static let romSize = 512 * 1024
    public static let ramSize = 4 * 1024 * 1024
    /// Below the 68000 autovector range at $FFFFF0, which stays undecoded here.
    public static let absentHighMemory: Range<UInt32> = 0xF00000..<0xFFFFF0
    /// The 6522 VIA at $E80000–$EFFFFF.
    public static let viaRange: Range<UInt32> = 0xE80000..<0xF00000
    public static let scsiRange: Range<UInt32> = 0x580000..<0x600000
    public var scsi = NCR53C80()
    public static let floppyRange: Range<UInt32> = 0xD00000..<0xE00000
    public var swim = SWIM()
    /// The floppy drives behind the replacement .Sony driver (`FloppyDriver`), which
    /// bypasses the SWIM: drive 1 at $F38000 and drive 2 at $F38020, in address space
    /// the Classic leaves empty. The driver addresses them as $50F38000, the Quadra's
    /// address, of which the 68000 puts out the low 24 bits.
    public static let floppyPortRange: Range<UInt32> = 0xF38000..<(0xF38000 + FloppyPort.spacing * UInt32(FloppyPort.driveCount))
    public var floppies = [FloppyPort](repeating: FloppyPort(), count: FloppyPort.driveCount)
    /// Whether the ROM carries the driver that uses `floppies`.
    public private(set) var hasFloppyDrive = false
    public static let sccReadRange: Range<UInt32> = 0x900000..<0xA00000
    public static let sccWriteRange: Range<UInt32> = 0xB00000..<0xC00000
    public var scc = SCC8530()
    public var adb = ADBTransceiver()
    /// PB6 gates SCSI IRQ active-low; an input DDR bit is not driven low.
    public var scsiInterruptEnabled: Bool {
        via.directionB & 0x40 != 0 && via.outputB & 0x40 == 0
    }
    public private(set) var overlayEnabled = true
    var rtc = RTCParameterRAM()
    /// PA reads $81; PB3 is ADB status. RTC uses PB0 data, PB1 clock, PB2 active-low select.
    /// RTC data reads low after reset; undriven control pins are assumed pulled high.
    public var via: VIA6522 = {
        var via = VIA6522()
        via.inputA = 0x81
        via.inputB = 0x08
        return via
    }()
    private let rom: [UInt8]
    private var ram = [UInt8](repeating: 0, count: ramSize)
    public let videoMode: ClassicVideoMode
    private var videoRAM: [UInt8]
    public var displayWidth: Int { videoMode.width }
    public var displayHeight: Int { videoMode.height }

    public static let screenWidth = 512
    public static let screenHeight = 342

    /// RAM-relative buffers, selected by VIA PA6.
    /// An undriven PA6 is assumed high, selecting the main buffer after reset.
    public var screenBase: UInt32 {
        if videoMode != .classic { return ClassicVideoMode.videoBase }
        let main = (via.outputA | ~via.directionA) & 0x40 != 0
        return UInt32(Self.ramSize - (main ? 0x5900 : 0xD900))
    }

    /// Packed physical scanout, copied without expanding each bit into a host pixel.
    public func packedFramebuffer() -> PackedFramebuffer {
        let count = displayWidth * displayHeight / 8
        let bytes = videoMode == .classic
            ? Array(ram[Int(screenBase)..<(Int(screenBase) + count)])
            : Array(videoRAM.prefix(count))
        var palette = [UInt32](repeating: 0, count: 256)
        palette[0] = 0xFFFFFF
        return PackedFramebuffer(width: displayWidth, height: displayHeight,
                                 rowBytes: displayWidth / 8, bitsPerPixel: 1,
                                 bytes: bytes, palette: palette)
    }

    /// Top-down 8-bit grayscale snapshot: MSB first, one is black, zero is white.
    /// Video reads physical memory even while the CPU sees the startup ROM overlay.
    public func screenPixels() -> [UInt8] {
        if videoMode != .classic {
            return (0..<(displayWidth * displayHeight)).map { pixel in
                videoRAM[pixel / 8] & (0x80 >> (pixel & 7)) == 0 ? 255 : 0
            }
        }
        let base = Int(screenBase)
        return (0..<(Self.screenWidth * Self.screenHeight)).map { pixel in
            ram[base + pixel / 8] & (0x80 >> (pixel & 7)) == 0 ? 255 : 0
        }
    }

    /// Classic/SE sound DMA always uses the main buffer; PA3 is SCC sync, not a bank select.
    /// The high byte of each of 370 words feeds PWM once per scanline (MAME mac128.cpp).
    /// Return its mean duty cycle, with PA0–2 resistor-weighted gain. PB7 is active-low enable.
    /// This is PCM approximation, not a simulation of the analog output filters.
    public func soundLevel(scanline: Int) -> Float {
        precondition((0..<370).contains(scanline))
        guard via.directionB & 0x80 != 0, via.outputB & 0x80 == 0 else { return 0 }
        let sample = ram[Self.ramSize - 0x300 + scanline * 2]
        let volume = via.outputA & via.directionA & 7
        let conductance: Float = 1 / 470 + (volume & 1 != 0 ? 1 / 470 : 0)
            + (volume & 2 != 0 ? 1 / 150 : 0) + (volume & 4 != 0 ? 1 / 68 : 0)
        let maximum: Float = 2 / 470 + 1 / 150 + 1 / 68
        return (Float(sample) + 97) / 352 * conductance / maximum
    }

    public init(rom: [UInt8], videoMode: ClassicVideoMode = .classic) throws {
        guard rom.count == Self.romSize else { throw MacintoshBusError.invalidROMSize(rom.count) }
        var prepared = try videoMode.prepareROM(rom)
        // A ROM without a .Sony resource is left alone and has no floppy drives.
        hasFloppyDrive = FloppyDriver.install(in: &prepared)
        self.rom = prepared
        self.videoMode = videoMode
        // Mac OS keeps local time in seconds since January 1, 1904.
        let now = Date()
        rtc.seconds = UInt32(truncatingIfNeeded: Int(now.timeIntervalSince1970) + 2_082_844_800
                             + TimeZone.current.secondsFromGMT(for: now))
        // An external CD-ROM drive, empty until a disc is inserted.
        scsi.cdrom = SCSICDROM()
        // Map the full 256 KiB video aperture; QuickDraw reads beyond the visible bitmap.
        videoRAM = [UInt8](repeating: 0, count: videoMode == .classic ? 0 : 0x40000)
    }

    public mutating func readByte(at address: UInt32) throws -> UInt8 {
        let address = address & 0x00FF_FFFF
        if videoMode != .classic {
            if address >= ClassicVideoMode.videoBase,
               address < ClassicVideoMode.videoBase + UInt32(videoRAM.count) {
                return videoRAM[Int(address - ClassicVideoMode.videoBase)]
            }
            if address >= ClassicVideoMode.setupBase,
               address < ClassicVideoMode.setupBase + UInt32(ClassicVideoMode.setupCode.count) {
                return ClassicVideoMode.setupCode[Int(address - ClassicVideoMode.setupBase)]
            }
        }
        switch address {
        case 0..<0x400000:
            return overlayEnabled ? rom[Int(address) & (Self.romSize - 1)] : ram[Int(address)]
        case 0x400000..<0x500000:
            return rom[Int(address) & (Self.romSize - 1)]
        case Self.scsiRange:
            return address & 1 == 0 ? try readSCSI(at: address) : 0
        case Self.sccReadRange:
            // Only the upper read lane is connected; the other lane has no side effects.
            return address & 1 == 0 ? readSCC(at: address) : 0
        case Self.floppyRange:
            return try swim.read(UInt8((address >> 9) & 15))
        case Self.viaRange:
            return via.read(Self.viaRegister(address))
        case Self.floppyPortRange:
            let register = address - Self.floppyPortRange.lowerBound
            return floppies[Int(register / FloppyPort.spacing)].read(Int(register % FloppyPort.spacing))
        case Self.absentHighMemory:
            // Nothing is mapped here. Reads return 0 as an assumed
            // deterministic value, not an electrical open-bus model.
            return 0
        default:
            throw MacintoshBusError.unmappedRead(address)
        }
    }

    public mutating func writeByte(_ value: UInt8, at address: UInt32) throws {
        let address = address & 0x00FF_FFFF
        if videoMode != .classic {
            if address >= ClassicVideoMode.videoBase,
               address < ClassicVideoMode.videoBase + UInt32(videoRAM.count) {
                videoRAM[Int(address - ClassicVideoMode.videoBase)] = value
                return
            }
            if address >= ClassicVideoMode.setupBase,
               address < ClassicVideoMode.setupBase + UInt32(ClassicVideoMode.setupCode.count) {
                return // Extension setup code is read-only, like ROM.
            }
        }
        switch address {
        case 0..<0x400000:
            // Initial overlay policy:
            // a low-memory write reveals RAM and completes the write.
            overlayEnabled = false
            ram[Int(address)] = value
        case 0x400000..<0x500000:
            break // ROM is read-only.
        case Self.scsiRange:
            try writeSCSI(value, at: address)
        case Self.sccWriteRange:
            try writeSCC(value, at: address)
        case Self.floppyRange:
            try swim.write(value, to: UInt8((address >> 9) & 15))
        case Self.viaRange:
            // The 68000 puts a byte on both data lanes, so either address reaches the VIA.
            let register = Self.viaRegister(address)
            via.write(value, to: register)
            if register == .orb || register == .ddrb {
                // Undriven state pins are assumed pulled high (idle after reset).
                let pins = via.outputB | ~via.directionB
                rtc.drive(pins)
                via.inputB = (via.inputB & ~1) | rtc.data
                adb.select((pins >> 4) & 3)
                adb.driveStatus(via: &via)
            }
        case Self.floppyPortRange:
            let register = address - Self.floppyPortRange.lowerBound
            floppies[Int(register / FloppyPort.spacing)].write(value, to: Int(register % FloppyPort.spacing))
        case Self.absentHighMemory:
            break // No device: writes have no effect.
        default:
            throw MacintoshBusError.unmappedWrite(address, value)
        }
    }

    /// The VIA sits on D8–D15 and is accessed once per bus cycle: a word read returns
    /// the register in both bytes, a word write uses the upper byte.
    public mutating func readWord(at address: UInt32) throws -> UInt16 {
        if Self.sccReadRange.contains(address & 0x00FF_FFFF) {
            return UInt16(readSCC(at: address)) << 8
        }
        if Self.scsiRange.contains(address & 0x00FF_FFFF) {
            return UInt16(try readSCSI(at: address & 0x00FF_FFFF)) << 8
        }
        if Self.viaRange.contains(address & 0x00FF_FFFF) || Self.floppyRange.contains(address & 0x00FF_FFFF) {
            let value = UInt16(try readByte(at: address))
            return value << 8 | value
        }
        return UInt16(try readByte(at: address)) << 8 | UInt16(try readByte(at: address &+ 1))
    }

    public mutating func readLong(at address: UInt32) throws -> UInt32 {
        UInt32(try readWord(at: address)) << 16 | UInt32(try readWord(at: address &+ 2))
    }

    public mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        if Self.sccWriteRange.contains(address & 0x00FF_FFFF) {
            return try writeSCC(UInt8(truncatingIfNeeded: value), at: address)
        }
        if Self.scsiRange.contains(address & 0x00FF_FFFF) {
            return try writeSCSI(UInt8(value >> 8), at: address & 0x00FF_FFFF)
        }
        if Self.floppyRange.contains(address & 0x00FF_FFFF) {
            // mac_iwm_w selects the lower lane for word writes.
            return try writeByte(UInt8(truncatingIfNeeded: value), at: address)
        }
        if Self.viaRange.contains(address & 0x00FF_FFFF) {
            return try writeByte(UInt8(value >> 8), at: address)
        }
        try writeByte(UInt8(value >> 8), at: address)
        try writeByte(UInt8(truncatingIfNeeded: value), at: address &+ 1)
    }

    public mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        try writeWord(UInt16(value >> 16), at: address)
        try writeWord(UInt16(truncatingIfNeeded: value), at: address &+ 2)
    }

    /// Advance the ADB transceiver in CPU clocks, including while the CPU is stopped.
    public mutating func advanceADB(_ clocks: Int) {
        adb.advance(clocks, via: &via)
    }

    public mutating func resetDevices() {
        overlayEnabled = true
        adb.reset(via: &via)
        via.reset()
        rtc.resetSerial()
        via.inputB &= ~1
        scsi.reset()
        swim.reset()
        scc.reset()
        for drive in floppies.indices { floppies[drive].reset() }
    }

    // A1 selects A/B, A2 selects data/control.
    private mutating func readSCC(at address: UInt32) -> UInt8 {
        let channel: SCC8530.Channel = address & 2 == 0 ? .b : .a
        return address & 4 == 0 ? scc.readControl(channel: channel) : scc.readData(channel: channel)
    }

    private mutating func writeSCC(_ value: UInt8, at address: UInt32) throws {
        let channel: SCC8530.Channel = address & 2 == 0 ? .b : .a
        if address & 4 == 0 {
            try scc.writeControl(value, channel: channel)
        } else {
            try scc.writeData(value, channel: channel)
        }
    }

    // A4–A6 select the register;
    // A9 selects pseudo-DMA for input-data reads/output-data writes only.
    // Reads occupy D8–D15; byte writes are smeared across both data lanes.
    private mutating func readSCSI(at address: UInt32) throws -> UInt8 {
        let register = NCR53C80.Register(rawValue: Int((address >> 4) & 7))!
        if address & 0x200 != 0 && register == .inputData {
            return try scsi.readDMA()
        }
        return scsi.read(register)
    }

    private mutating func writeSCSI(_ value: UInt8, at address: UInt32) throws {
        let register = NCR53C80.Register(rawValue: Int((address >> 4) & 7))!
        if address & 0x200 != 0 && register == .data {
            return try scsi.writeDMA(value)
        }
        try scsi.write(value, to: register)
    }

    /// Register select is A9–A12 (word offset >> 8), so the ROM's
    /// vBase $EFE1FE with a $200 register stride reaches all sixteen registers.
    static func viaRegister(_ address: UInt32) -> VIA6522.Register {
        VIA6522.Register(rawValue: Int((address >> 9) & 0x0F))!
    }
}
