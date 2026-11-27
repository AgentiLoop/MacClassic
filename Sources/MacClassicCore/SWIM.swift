/// Idle SWIM IWM/ISM registers, with no attached floppy drives.
/// Register semantics follow MAME src/devices/machine/swim1.cpp
/// (read/write, ism_read/write, iwm_control). No disk timing or transfers.
public struct SWIM: Equatable, Sendable {
    public enum UnsupportedOperation: Error, Equatable {
        case motorActivation
        case activeTransfer
        case fifoWrite
    }

    public private(set) var phases: UInt8 = 0
    public private(set) var control: UInt8 = 0
    public private(set) var mode: UInt8 = 0
    public private(set) var enhancedMode: UInt8 = 0
    public private(set) var setup: UInt8 = 0
    public var isEnhanced: Bool { enhancedMode & 0x40 != 0 }
    private var parameters = [UInt8](repeating: 0, count: 16)
    private var parameterIndex = 0
    private var error: UInt8 = 0
    private var enhancedSequence = 0

    public init() {}

    public mutating func reset() {
        self = Self()
    }

    public mutating func read(_ register: UInt8) throws -> UInt8 {
        if isEnhanced {
            switch register & 7 {
            case 0, 1:
                error = 4 // Empty FIFO, not disk data.
                return 0xFF
            case 2:
                let result = error
                error = 0
                return result
            case 3:
                let result = parameters[parameterIndex]
                parameterIndex = (parameterIndex + 1) & 15
                return result
            case 4: return phases
            case 5: return setup
            case 6: return enhancedMode
            default:
                // No drive: sense high. Empty FIFO is writable, never readable.
                return 0x0C | (error != 0 ? 0x20 : 0) | (enhancedMode & 0x10 != 0 ? 0xC0 : 0)
            }
        }
        // Reads operate the switches too, with zero on the mode-write path.
        try access(register & 15, value: 0)
        switch control & 0xC0 {
        case 0x40: return 0x80 | (mode & 0x1F) // no drive: sense line high
        case 0x80: return 0xBF // idle write handshake reset value
        default: return 0xFF // inactive data port, or both Q6/Q7 high
        }
    }

    public mutating func write(_ value: UInt8, to register: UInt8) throws {
        guard isEnhanced else {
            try access(register & 15, value: value)
            return
        }
        // Reads mirror on bit 3; writes to the upper eight registers do nothing.
        switch register & 15 {
        case 0...2: throw UnsupportedOperation.fifoWrite
        case 3:
            parameters[parameterIndex] = value
            parameterIndex = (parameterIndex + 1) & 15
        case 4: phases = value
        case 5: setup = value
        case 6:
            enhancedMode &= ~value
            parameterIndex = 0
        case 7:
            let next = enhancedMode | value
            guard next & 0x80 == 0 else { throw UnsupportedOperation.motorActivation }
            guard next & 0x08 == 0 else { throw UnsupportedOperation.activeTransfer }
            enhancedMode = next
        default: break
        }
        // FIFO clear leaves the error latch intact. The FIFO is always empty here.
    }

    private mutating func access(_ register: UInt8, value: UInt8) throws {
        let mask = UInt8(1) << (register >> 1)
        let setting = register & 1 != 0
        let nextControl = register < 8 ? control
            : (setting ? control | mask : control & ~mask)
        guard nextControl & 0x10 == 0 else {
            throw UnsupportedOperation.motorActivation
        }

        // Four consecutive Q7-high accesses with bit 6 = 1,0,1,1 unlock ISM.
        // Any intervening switch access or incorrect bit restarts the sequence.
        let expectedHigh = enhancedSequence != 1
        let nextSequence = register == 15 && (value & 0x40 != 0) == expectedHigh
            ? enhancedSequence + 1 : 0
        if nextSequence == 4 { enhancedMode |= 0x40 }

        enhancedSequence = nextSequence == 4 ? 0 : nextSequence
        control = nextControl
        if register < 8 {
            phases = setting ? phases | mask : phases & ~mask
        }
        if control & 0xC0 == 0xC0 && setting {
            mode = value
        }
    }
}
