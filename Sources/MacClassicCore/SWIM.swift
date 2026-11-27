/// Idle SWIM IWM/ISM registers, with no attached floppy drives or disk transfers.
/// Models register state and motor shutdown delay, not disk rotation or flux timing.
/// Historical reference: MAME src/devices/machine/swim1.cpp (read/write,
/// ism_read/write, iwm_control); no source revision is recorded.
public struct SWIM: Equatable, Sendable {
    public enum UnsupportedOperation: Error, Equatable {
        case activeTransfer
        case fifoWrite
    }

    public private(set) var phases: UInt8 = 0
    public private(set) var control: UInt8 = 0
    public private(set) var mode: UInt8 = 0
    public private(set) var enhancedMode: UInt8 = 0
    public private(set) var setup: UInt8 = 0
    public var isEnhanced: Bool { enhancedMode & 0x40 != 0 }
    public private(set) var motorActive = false
    // 8,388,608 SWIM half-clocks; Classic SWIM runs at twice CPU clock.
    public static let motorOffDelayClocks = 2_097_152
    private var motorOffClocks = 0

    public mutating func advance(_ clocks: Int) {
        guard motorOffClocks > 0 else { return }
        motorOffClocks = max(0, motorOffClocks - clocks)
        if motorOffClocks == 0 { motorActive = false }
    }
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
        case 0: return motorActive ? 0 : 0xFF // No drive flux: data never becomes ready.
        case 0x40: return 0x80 | (motorActive ? 0x20 : 0) | (mode & 0x1F)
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
            // Bit 7 gates drive selection; with no drives attached it only latches.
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
        let nextActive = nextControl & 0x10 != 0
            || (motorActive && (control & 0x10 == 0 || mode & 4 == 0))
        // Read polling with no drive is supported; the write engine is not.
        guard !nextActive || nextControl & 0x80 == 0 else {
            throw UnsupportedOperation.activeTransfer
        }
        if nextControl & 0x10 != 0 {
            motorActive = true
            motorOffClocks = 0
        } else if control & 0x10 != 0 && motorActive {
            motorActive = nextActive
            motorOffClocks = nextActive ? Self.motorOffDelayClocks : 0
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
