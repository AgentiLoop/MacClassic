import M68K

public enum MacintoshBusError: Error, Equatable {
    case invalidROMSize(Int)
    case unmappedRead(UInt32)
    case unmappedWrite(UInt32, UInt8)
}

/// Initial 4 MiB Macintosh Classic bus. Unimplemented devices stop execution with
/// a host diagnostic rather than returning invented register values.
public struct MacintoshBus: M68KBus {
    public static let romSize = 512 * 1024
    public static let ramSize = 4 * 1024 * 1024
    /// Below the 68000 autovector range at $FFFFF0, which stays undecoded here.
    public static let absentHighMemory: Range<UInt32> = 0xF00000..<0xFFFFF0
    /// MAME macse_map: the 6522 VIA at $E80000–$EFFFFF.
    public static let viaRange: Range<UInt32> = 0xE80000..<0xF00000
    public private(set) var overlayEnabled = true
    /// Port inputs follow MAME's SE/Classic handlers: PA reads $81 (mac_via_in_a);
    /// PB bit 3 is high while no ADB interrupt is pending and the RTC data bit (0) is
    /// low because the RTC is not emulated yet (mac_via_in_b_se).
    public var via: VIA6522 = {
        var via = VIA6522()
        via.inputA = 0x81
        via.inputB = 0x08
        return via
    }()
    private let rom: [UInt8]
    private var ram = [UInt8](repeating: 0, count: ramSize)

    public init(rom: [UInt8]) throws {
        guard rom.count == Self.romSize else { throw MacintoshBusError.invalidROMSize(rom.count) }
        self.rom = rom
    }

    public mutating func readByte(at address: UInt32) throws -> UInt8 {
        let address = address & 0x00FF_FFFF
        switch address {
        case 0..<0x400000:
            return overlayEnabled ? rom[Int(address) & (Self.romSize - 1)] : ram[Int(address)]
        case 0x400000..<0x500000:
            return rom[Int(address) & (Self.romSize - 1)]
        case Self.viaRange:
            return via.read(Self.viaRegister(address))
        case Self.absentHighMemory:
            // MAME macse_map (used by macclasc) installs nothing here; its memory
            // map comment calls it "Open bus???". Reads return 0 as an assumed
            // deterministic value, not an electrical open-bus model.
            return 0
        default:
            throw MacintoshBusError.unmappedRead(address)
        }
    }

    public mutating func writeByte(_ value: UInt8, at address: UInt32) throws {
        let address = address & 0x00FF_FFFF
        switch address {
        case 0..<0x400000:
            // Initial overlay policy follows MAME mac128.cpp ram_w_se:
            // a low-memory write reveals RAM and completes the write.
            overlayEnabled = false
            ram[Int(address)] = value
        case 0x400000..<0x500000:
            break // ROM is read-only.
        case Self.viaRange:
            // The 68000 puts a byte on both data lanes, so either address reaches the VIA.
            via.write(value, to: Self.viaRegister(address))
        case Self.absentHighMemory:
            break // No device: writes have no effect.
        default:
            throw MacintoshBusError.unmappedWrite(address, value)
        }
    }

    /// The VIA sits on D8–D15 and is accessed once per bus cycle: a word read returns
    /// the register in both bytes (as MAME mac_via_r does), a word write uses the upper byte.
    public mutating func readWord(at address: UInt32) throws -> UInt16 {
        if Self.viaRange.contains(address & 0x00FF_FFFF) {
            let value = UInt16(try readByte(at: address))
            return value << 8 | value
        }
        return UInt16(try readByte(at: address)) << 8 | UInt16(try readByte(at: address &+ 1))
    }

    public mutating func readLong(at address: UInt32) throws -> UInt32 {
        UInt32(try readWord(at: address)) << 16 | UInt32(try readWord(at: address &+ 2))
    }

    public mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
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

    public mutating func resetDevices() {
        overlayEnabled = true
        via.reset()
    }

    /// Register select is A9–A12 (MAME mac_via_r: word offset >> 8), so the ROM's
    /// vBase $EFE1FE with a $200 register stride reaches all sixteen registers.
    static func viaRegister(_ address: UInt32) -> VIA6522.Register {
        VIA6522.Register(rawValue: Int((address >> 9) & 0x0F))!
    }
}
