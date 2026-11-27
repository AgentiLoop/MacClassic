/// NCR 53C80 initiator register subset with an empty SCSI bus (no targets).
/// Register/reset semantics follow MAME machine/ncr5380.cpp and ncr5380.h.
/// Arbitration, target/test modes and transfers deliberately report diagnostics.
public struct NCR53C80: Equatable, Sendable {
    public enum Register: Int, Sendable {
        case data = 0, initiatorCommand, mode, targetCommand
        case busStatus, busAndStatus, inputData, resetParityInterrupt
    }

    public enum UnsupportedOperation: Error, Equatable {
        case arbitration, targetMode, testMode, blockDMA, dmaTransfer
    }

    public private(set) var outputData: UInt8 = 0
    public private(set) var initiatorCommand: UInt8 = 0
    public private(set) var mode: UInt8 = 0
    public private(set) var targetCommand: UInt8 = 0
    public private(set) var selectEnable: UInt8 = 0
    public private(set) var interruptRequested = false
    private var busyError = false

    public init() {}

    public mutating func reset() {
        self = Self()
    }

    public mutating func read(_ register: Register) -> UInt8 {
        switch register {
        case .data:
            // With no target, phase lines stay at DATA OUT. Only the initiator
            // can drive data, and only when its expected phase matches.
            return initiatorCommand & 0x81 == 0x01 && targetCommand & 7 == 0 ? outputData : 0
        case .initiatorCommand: return initiatorCommand
        case .mode: return mode
        case .targetCommand: return targetCommand
        case .busStatus:
            if initiatorCommand & 0x80 != 0 { return 0x80 }
            return (initiatorCommand & 0x08 != 0 ? 0x40 : 0)
                | (initiatorCommand & 0x04 != 0 ? 0x02 : 0)
        case .busAndStatus:
            let control = initiatorCommand & 0x80 == 0 ? initiatorCommand : 0
            return (interruptRequested ? 0x10 : 0)
                | (targetCommand & 7 == 0 ? 0x08 : 0)
                | (busyError ? 0x04 : 0)
                | (control & 0x02)
                | (control & 0x10 != 0 ? 0x01 : 0)
        case .inputData: return 0 // No REQ/ACK transfer has latched a byte.
        case .resetParityInterrupt:
            interruptRequested = false
            busyError = false
            return 0
        }
    }

    public mutating func write(_ value: UInt8, to register: Register) throws {
        switch register {
        case .data: outputData = value
        case .initiatorCommand:
            guard value & 0x40 == 0 else { throw UnsupportedOperation.testMode }
            if value & 0x80 != 0 {
                // A rising RST resets registers and latches IRQ. Holding RST
                // after acknowledging IRQ must not trigger another interrupt.
                if initiatorCommand & 0x80 == 0 {
                    reset()
                    interruptRequested = true
                }
            } else if initiatorCommand & 0x08 != 0 && value & 0x08 == 0 && mode & 4 != 0 {
                busyError = true
                interruptRequested = true
            }
            initiatorCommand = value & 0x9F // AIP and lost-arbitration are read-only.
        case .mode:
            guard value & 1 == 0 else { throw UnsupportedOperation.arbitration }
            guard value & 0x40 == 0 else { throw UnsupportedOperation.targetMode }
            guard value & 0x80 == 0 else { throw UnsupportedOperation.blockDMA }
            if value & 4 == 0 { busyError = false }
            mode = value
        case .targetCommand:
            targetCommand = value & 0x7F // Last-byte-sent is read-only on the 53C80.
        case .busStatus: selectEnable = value
        case .busAndStatus, .resetParityInterrupt:
            // Writes start DMA send/initiator receive only when DMA is enabled.
            if mode & 2 != 0 { throw UnsupportedOperation.dmaTransfer }
        case .inputData:
            break // Start DMA target receive has no effect in initiator mode.
        }
    }
}
