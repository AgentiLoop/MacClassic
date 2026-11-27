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
    public private(set) var overlayEnabled = true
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
        case Self.absentHighMemory:
            break // No device: writes have no effect.
        default:
            throw MacintoshBusError.unmappedWrite(address, value)
        }
    }


    public mutating func readWord(at address: UInt32) throws -> UInt16 {
        UInt16(try readByte(at: address)) << 8 | UInt16(try readByte(at: address &+ 1))
    }

    public mutating func readLong(at address: UInt32) throws -> UInt32 {
        UInt32(try readWord(at: address)) << 16 | UInt32(try readWord(at: address &+ 2))
    }

    public mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        try writeByte(UInt8(value >> 8), at: address)
        try writeByte(UInt8(truncatingIfNeeded: value), at: address &+ 1)
    }

    public mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        try writeWord(UInt16(value >> 16), at: address)
        try writeWord(UInt16(truncatingIfNeeded: value), at: address &+ 2)
    }

    public mutating func resetDevices() {
        overlayEnabled = true
    }
}
