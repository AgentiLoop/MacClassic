/// Silent Enhanced Apple Sound Chip (343S1036) register model for Quadra 700 bring-up.
/// Reference: MAME src/devices/sound/asc.cpp (asc_base_device::read/write,
/// asc_easc_device::read/write/get_version), retrieved November 28, 2026; not hardware-verified.
/// No audio is produced: FIFO bytes are discarded as if played instantly, and the
/// sound interrupt (VIA2 CB1) is never raised. Offsets are relative to $50014000.
public struct EASC: Equatable, Sendable {
    public static let version: UInt8 = 0xB0
    /// Registers $800–$FFF.
    public private(set) var registers = [UInt8](repeating: 0, count: 0x800)
    private var irqEnable: (UInt8, UInt8) = (1, 1)

    public init() { reset() }

    public static func == (lhs: EASC, rhs: EASC) -> Bool {
        lhs.registers == rhs.registers && lhs.irqEnable == rhs.irqEnable
    }

    public mutating func reset() {
        registers = [UInt8](repeating: 0, count: 0x800)
        irqEnable = (1, 1)
    }

    public func read(_ offset: Int) -> UInt8 {
        switch offset {
        case 0..<0x800: return 0 // FIFO contents are not retained by this silent model.
        case 0x800: return Self.version
        // FIFO playback drains instantly: both FIFOs report half-empty and empty in FIFO mode.
        case 0x804: return registers[4] | (registers[1] & 1 != 0 ? 0x0F : 0)
        case 0x807: return 3 // Read-only on EASC: 44.1 kHz.
        case 0xF09: return irqEnable.0
        case 0xF29: return irqEnable.1
        case 0x1000...: return 0xFF
        default: return registers[offset - 0x800]
        }
    }

    public mutating func write(_ value: UInt8, to offset: Int) {
        switch offset {
        case 0..<0x800, 0x1000...: break
        case 0x801:
            registers[1] = value & 1
            registers[4] |= 0x08 // Playback FIFO empty.
        case 0x802: break
        case 0xF09: irqEnable.0 = value & 1
        case 0xF29: irqEnable.1 = value & 1
        default: registers[offset - 0x800] = value
        }
    }
}
