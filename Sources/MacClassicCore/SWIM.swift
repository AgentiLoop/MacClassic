/// SWIM's power-on IWM compatibility mode, with no attached floppy drives.
/// Idle register semantics follow MAME src/devices/machine/swim1.cpp
/// (device_reset, read, iwm_control, iwm_mode_w). Active and enhanced modes
/// stop explicitly rather than fabricate disk data or drive-sense signals.
public struct SWIM: Equatable, Sendable {
    public enum UnsupportedOperation: Error, Equatable {
        case motorActivation
        case enhancedMode
    }

    public private(set) var phases: UInt8 = 0
    public private(set) var control: UInt8 = 0
    public private(set) var mode: UInt8 = 0
    private var enhancedSequence = 0

    public init() {}

    public mutating func reset() {
        self = Self()
    }

    public mutating func read(_ register: UInt8) throws -> UInt8 {
        // Reads operate the switches too, with zero on the mode-write path.
        try access(register & 15, value: 0)
        switch control & 0xC0 {
        case 0x40: return 0x80 | (mode & 0x1F) // no drive: sense line high
        case 0x80: return 0xBF // idle write handshake reset value
        default: return 0xFF // inactive data port, or both Q6/Q7 high
        }
    }

    public mutating func write(_ value: UInt8, to register: UInt8) throws {
        try access(register & 15, value: value)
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
        guard nextSequence != 4 else { throw UnsupportedOperation.enhancedMode }

        enhancedSequence = nextSequence
        control = nextControl
        if register < 8 {
            phases = setting ? phases | mask : phases & ~mask
        }
        if control & 0xC0 == 0xC0 && setting {
            mode = value
        }
    }
}
