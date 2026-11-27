import Foundation

/// NCR 53C80 initiator with one SCSI target at ID 0.
/// Handshakes are synchronous; arbitration assumes no competing initiator.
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
    public private(set) var disk: SCSIDisk?
    private var busyError = false
    private var arbitrating = false
    private var selected = false
    private var request = false
    private var phase: UInt8 = 0
    private var inputData: UInt8 = 0
    private var command: [UInt8] = []
    private var response: [UInt8] = []
    private var position = 0
    private var status: UInt8 = 0
    private var dmaDirection: UInt8 = 0 // 1 send, 2 receive
    private var acknowledged = false

    public init() {}

    private var dataOutCount = 0
    public mutating func attachDisk(_ image: [UInt8], writable: Bool = false) throws {
        disk = try SCSIDisk(image: image, writable: writable)
        reset()
    }

    public mutating func attachWritableDisk(at url: URL) throws {
        disk = try SCSIDisk(writableImageAt: url)
        reset()
    }

    public mutating func reset() {
        let attached = disk
        self = Self()
        disk = attached
        disk?.reset()
    }

    private var phaseMatches: Bool { targetCommand & 7 == phase }
    private var busy: Bool { selected || arbitrating || initiatorCommand & 8 != 0 }
    private var dmaReady: Bool {
        mode & 2 != 0 && request && phaseMatches &&
            (dmaDirection == 2 ? phase & 1 != 0 : dmaDirection == 1 && phase & 1 == 0)
    }
    private var busData: UInt8 {
        if selected && phase & 1 != 0 {
            switch phase {
            case 1: return response[position]
            case 3: return status
            default: return 0 // command complete message
            }
        }
        return arbitrating || initiatorCommand & 0x81 == 1 && phaseMatches ? outputData : 0
    }

    public mutating func read(_ register: Register) -> UInt8 {
        switch register {
        case .data: return busData
        case .initiatorCommand: return initiatorCommand | (arbitrating ? 0x40 : 0)
        case .mode: return mode
        case .targetCommand: return targetCommand
        case .busStatus:
            if initiatorCommand & 0x80 != 0 { return 0x80 }
            return (busy ? 0x40 : 0) | (request ? 0x20 : 0) | (phase << 2)
                | (initiatorCommand & 4 != 0 ? 2 : 0)
        case .busAndStatus:
            let control = initiatorCommand & 0x80 == 0 ? initiatorCommand : 0
            return (interruptRequested ? 0x10 : 0) | (phaseMatches ? 8 : 0)
                | (dmaReady ? 0x40 : 0) | (busyError ? 4 : 0)
                | (control & 2) | (control & 0x10 != 0 ? 1 : 0)
        case .inputData: return inputData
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
            let old = initiatorCommand
            let wasBusy = busy
            if value & 0x80 != 0 {
                if old & 0x80 == 0 {
                    reset()
                    interruptRequested = true
                }
                initiatorCommand = value & 0x9F
                return
            }
            initiatorCommand = value & 0x9F
            // Selection completes after the initiator releases BSY with SEL asserted.
            if !selected && value & 0x0C == 4 && outputData & 1 != 0
                && outputData.nonzeroBitCount == 2 && disk != nil {
                selected = true
                phase = 0
                request = false
                command = []
                response = []
                position = 0
            }
            if selected && old & 4 != 0 && value & 4 == 0 {
                setPhase(value & 2 != 0 ? 6 : 2) // MESSAGE OUT or COMMAND
            }
            if selected && value & 0x10 != 0 && old & 0x10 == 0 && request {
                inputData = busData
                request = false
                acknowledged = true
            }
            if acknowledged && value & 0x10 == 0 && old & 0x10 != 0 {
                acknowledged = false
                try transfer(outputData)
            }
            if wasBusy && !busy && mode & 4 != 0 {
                busyError = true
                interruptRequested = true
            }
        case .mode:
            guard value & 0x40 == 0 else { throw UnsupportedOperation.targetMode }
            guard value & 0x80 == 0 else { throw UnsupportedOperation.blockDMA }
            if value & 4 == 0 { busyError = false }
            if value & 1 == 0 { arbitrating = false }
            else if mode & 1 == 0 && !busy { arbitrating = true }
            if value & 2 == 0 { dmaDirection = 0 }
            mode = value
        case .targetCommand: targetCommand = value & 0x7F
        case .busStatus: selectEnable = value
        case .busAndStatus:
            if mode & 2 != 0 { dmaDirection = 1 }
        case .resetParityInterrupt:
            if mode & 2 != 0 { dmaDirection = 2 }
        case .inputData: break
        }
    }

    public mutating func readDMA() throws -> UInt8 {
        guard dmaReady, dmaDirection == 2 else { throw UnsupportedOperation.dmaTransfer }
        inputData = busData
        let byte = inputData
        try transfer(0)
        return byte
    }

    public mutating func writeDMA(_ byte: UInt8) throws {
        guard dmaReady, dmaDirection == 1 else { throw UnsupportedOperation.dmaTransfer }
        outputData = byte
        try transfer(byte)
    }

    private mutating func setPhase(_ next: UInt8) {
        phase = next
        request = true
        if mode & 2 != 0 && !phaseMatches { interruptRequested = true }
    }

    private mutating func transfer(_ byte: UInt8) throws {
        switch phase {
        case 6: // IDENTIFY; disconnects are not used by this target.
            if byte & 0x80 != 0 && byte & 7 == 0 { setPhase(2) }
            else {
                response = [7] // MESSAGE REJECT
                setPhase(7)
            }
        case 2:
            command.append(byte)
            if command.count == SCSIDisk.commandLength(command[0]) {
                let result = disk!.execute(command)
                response = result.data
                status = result.status
                position = 0
                dataOutCount = result.dataOutCount
                setPhase(dataOutCount > 0 ? 0 : response.isEmpty ? 3 : 1)
            } else { request = true }
        case 0:
            response.append(byte)
            if response.count == dataOutCount {
                request = false
                status = try disk!.completeWrite(response).status
                response = []
                setPhase(3)
            } else { request = true }
        case 1:
            position += 1
            if position == response.count { setPhase(3) }
            else { request = true }
        case 3:
            response = []
            setPhase(7)
        case 7:
            if response == [7] {
                response = []
                setPhase(2)
            } else {
                selected = false
                request = false
                phase = 0
                dmaDirection = 0
                if mode & 4 != 0 {
                    busyError = true
                    interruptRequested = true
                }
            }
        default: break
        }
    }
}
