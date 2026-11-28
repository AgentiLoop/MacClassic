import M68K

/// Quadra 700 bring-up harness, not yet a bootable machine.
/// CPU implementation stays in M68K; physical mapping stays here.
public struct Quadra700 {
    public var cpu = MC68040()
    public var bus: Quadra700Bus
    public private(set) var executedInstructions: UInt64 = 0

    public init(rom: [UInt8]) throws {
        bus = try Quadra700Bus(rom: rom)
        try reset()
    }

    public mutating func reset() throws {
        bus.restoreROMOverlay()
        try cpu.reset(memory: &bus)
        executedInstructions = 0
    }

    public mutating func step() throws {
        try cpu.step(memory: &bus)
        executedInstructions &+= 1
    }
}

public enum Quadra700BusError: Error, Equatable {
    case invalidROMSize(Int)
    case unmappedRead(UInt32)
    case unmappedWrite(UInt32, UInt8)
}

/// Initial RAM/ROM decode only. No I/O, interrupts, video, SCSI or timing yet.
/// Reference: MAME src/mame/apple/macquadra700.cpp, quadra700_map,
/// rom_switch_r, machine_reset and macqd700 (reviewed November 28, 2026).
/// ROM reads at $40000000–$4FFFFFFF release the low-memory overlay.
/// 36 MiB models 4 MiB onboard plus four 8 MiB SIMMs; addresses are not truncated.
/// RAM outside the 1 MiB overlay is available from reset as a bring-up policy.
/// Writes to ROM are ignored. Unimplemented device accesses throw host diagnostics.
public struct Quadra700Bus: M68KBus {
    public static let ramSize = 36 * 1024 * 1024
    public static let romSize = 1024 * 1024
    public private(set) var ram: [UInt8]
    public let rom: [UInt8]
    public private(set) var overlayEnabled = true

    public init(rom: [UInt8]) throws {
        guard rom.count == Self.romSize else { throw Quadra700BusError.invalidROMSize(rom.count) }
        self.rom = rom
        ram = [UInt8](repeating: 0, count: Self.ramSize)
    }

    public mutating func restoreROMOverlay() {
        overlayEnabled = true
    }

    public mutating func readByte(at address: UInt32) throws -> UInt8 {
        if (0x4000_0000..<0x5000_0000).contains(address) {
            overlayEnabled = false
            return rom[Int(address & 0x000F_FFFF)]
        }
        if overlayEnabled && address < UInt32(Self.romSize) { return rom[Int(address)] }
        if address < UInt32(Self.ramSize) { return ram[Int(address)] }
        throw Quadra700BusError.unmappedRead(address)
    }

    public mutating func writeByte(_ value: UInt8, at address: UInt32) throws {
        if (0x4000_0000..<0x5000_0000).contains(address) { return }
        if overlayEnabled && address < UInt32(Self.romSize) { return }
        if address < UInt32(Self.ramSize) {
            ram[Int(address)] = value
            return
        }
        throw Quadra700BusError.unmappedWrite(address, value)
    }

    public mutating func readWord(at address: UInt32) throws -> UInt16 {
        let high = try readByte(at: address)
        return UInt16(high) << 8 | UInt16(try readByte(at: address &+ 1))
    }

    public mutating func readLong(at address: UInt32) throws -> UInt32 {
        let high = try readWord(at: address)
        return UInt32(high) << 16 | UInt32(try readWord(at: address &+ 2))
    }

    public mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        try writeByte(UInt8(value >> 8), at: address)
        try writeByte(UInt8(truncatingIfNeeded: value), at: address &+ 1)
    }

    public mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        try writeWord(UInt16(value >> 16), at: address)
        try writeWord(UInt16(truncatingIfNeeded: value), at: address &+ 2)
    }

    // No external devices are implemented yet. CPU RESET does not reinitialize RAM
    // or the CPU; board reset explicitly restores the overlay in Quadra700.reset().
    public mutating func resetDevices() {}
}
