/// DP83932C SONIC Ethernet register model with no attached network.
/// Register masks, reset values and command semantics follow MAME
/// src/devices/machine/dp83932c.cpp (regmask, device_reset, reg_w, command), retrieved
/// November 28, 2026; not hardware-verified. Transmit and receive DMA are not modelled:
/// a transmit command completes at once with "no carrier" status, and nothing is received.
/// On the Quadra 700 each 16-bit register occupies the low word of a long ($5000A000 + 4n).
public struct SONIC: Equatable, Sendable {
    static let masks: [UInt16] = [
        0x03BF, 0xBFFF, 0xFE00, 0xF000, 0x7FFF, 0x7FFF, 0xFFFF, 0xFFFF,
        0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF,
        0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFE, 0xFFFE, 0xFFFE,
        0xFFFE, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF,
        0xFFFF, 0x000F, 0x0000, 0x0000, 0x0000, 0xFFFF, 0xFFFE, 0x001F,
        0x0000, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0x0000,
        0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF,
        0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xF017
    ]
    public private(set) var registers = [UInt16](repeating: 0, count: 64)
    private var writeLatch: UInt16 = 0

    public init() {
        registers[0x28] = 6 // silicon revision DP83932CVF
        reset()
    }

    public var interruptRequested: Bool { registers[5] & registers[4] != 0 }

    public mutating func reset() {
        registers[0] = 0x0080 | 0x0010 | 0x0004
        registers[1] &= ~0xA000
        registers[2] &= ~0x6600
        registers[3] = (registers[3] | 0x0101) & ~0xF002
        registers[4] = 0
        registers[5] = 0
        registers[0x13] = 0x02F8
        registers[0x25] = 0
        registers[0x2B] = 0
        registers[0x3F] = 0
    }

    public func read(_ offset: Int) -> UInt8 {
        let value = registers[(offset >> 2) & 0x3F]
        switch offset & 3 {
        case 2: return UInt8(value >> 8)
        case 3: return UInt8(truncatingIfNeeded: value)
        default: return 0
        }
    }

    public mutating func write(_ value: UInt8, to offset: Int) {
        switch offset & 3 {
        case 2: writeLatch = (writeLatch & 0x00FF) | UInt16(value) << 8
        case 3:
            writeLatch = (writeLatch & 0xFF00) | UInt16(value)
            writeRegister((offset >> 2) & 0x3F, writeLatch)
            writeLatch = 0
        default: break
        }
    }

    private mutating func writeRegister(_ index: Int, _ data: UInt16) {
        let mask = Self.masks[index]
        switch index {
        case 0:
            if registers[0] & 0x80 != 0 {
                if data & 0x80 == 0 { registers[0] &= ~0x80 }
            } else if data & 0x80 != 0 {
                registers[0] = (registers[0] & ~0x0303) | 0x0084
            } else {
                execute(data & mask)
            }
        case 5: registers[5] &= ~(data & mask)
        case 0x2C, 0x2D, 0x2E: registers[index] = ~data
        default:
            if mask != 0 { registers[index] = (registers[index] & ~mask) | (data & mask) }
        }
    }

    private mutating func execute(_ command: UInt16) {
        if command & 0x0001 != 0 { registers[0] &= ~0x0002 }
        if command & 0x0002 != 0 {
            registers[3] = (registers[3] & 0xF000) | 0x0100 // no carrier sense
            registers[5] |= 0x0200 // transmission done
        }
        if command & 0x0004 != 0 { registers[0] = (registers[0] & ~0x0008) | 0x0004 }
        if command & 0x0008 != 0 { registers[0] = (registers[0] & ~0x0004) | 0x0008 }
        if command & 0x0010 != 0 { registers[0] = (registers[0] & ~0x0020) | 0x0010 }
        if command & 0x0020 != 0 { registers[0] = (registers[0] & ~0x0010) | 0x0020 }
        if command & 0x0200 != 0 { registers[5] |= 0x1000 } // load CAM done
    }
}
