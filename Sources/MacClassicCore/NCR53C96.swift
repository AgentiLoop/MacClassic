import Foundation
/// NCR 53C96 SCSI controller with an instant, transaction-level SCSI bus.
/// Register map, command set, interrupt/sequence semantics and FIFO/DMA behaviour follow
/// MAME src/devices/machine/ncr53c90.cpp (ncr53c94_device), retrieved November 28, 2026;
/// not hardware-verified. Bus phases complete immediately: no arbitration, selection
/// timeout, REQ/ACK timing, synchronous transfers, parity or target mode. Each SCSI ID
/// may hold one `SCSIDisk`, and `cdromID` the CD-ROM drive; the controller is always the
/// initiator.
public struct NCR53C96: Equatable, Sendable {
    public enum Phase: UInt8, Sendable {
        case dataOut = 0, dataIn = 1, command = 2, status = 3, messageOut = 6, messageIn = 7
    }

    public private(set) var targets: [SCSIDisk?] = Array(repeating: nil, count: 8)
    /// Apple's internal CD-ROM drives sat at ID 3.
    public static let cdromID = 3
    /// The CD-ROM drive, present whether or not it holds a disc; nil for no drive.
    public var cdrom: SCSICDROM?
    private var fifo: [UInt8] = []
    private var transferCount: UInt32 = 0
    private var transferCounter: UInt32 = 0
    private var command: UInt8 = 0
    private var statusBits: UInt8 = 0
    private var interruptStatus: UInt8 = 0
    private var sequenceStep: UInt8 = 0
    private var busID: Int = 0
    private var configuration: [UInt8] = [0, 0, 0] // config 1, 2, 3
    private var dmaCommand = false

    private var connected: Int?
    public private(set) var phase: Phase?
    private var dataIn: ArraySlice<UInt8> = []
    private var dataOutExpected = 0
    private var dataOut: [UInt8] = []
    private var targetStatus: UInt8 = 0
    private var pendingSelection: (atn: Bool, stop: Bool)?
    /// Message/command bytes already sent to the target during the current selection.
    private var selectionBytes: [UInt8] = []

    /// Set MACCLASSIC_SCSI_TRACE=1 to log register traffic for bring-up.
    public var trace = ProcessInfo.processInfo.environment["MACCLASSIC_SCSI_TRACE"] != nil

    public init() {}

    public static func == (lhs: NCR53C96, rhs: NCR53C96) -> Bool {
        lhs.targets == rhs.targets && lhs.cdrom == rhs.cdrom && lhs.fifo == rhs.fifo && lhs.transferCounter == rhs.transferCounter
            && lhs.interruptStatus == rhs.interruptStatus && lhs.phase == rhs.phase && lhs.dataIn == rhs.dataIn
            && lhs.dataOut == rhs.dataOut && lhs.connected == rhs.connected
    }

    public var interruptRequested: Bool { interruptStatus != 0 }
    /// DMA request: data waiting to be read, or room for data to be written.
    public var dmaRequested: Bool {
        guard dmaCommand else { return false }
        if pendingSelection != nil { return transferCounter > 0 && fifo.count < 16 }
        guard let phase else { return false }
        if phase == .dataIn { return !fifo.isEmpty }
        if phase == .dataOut { return statusBits & 0x10 == 0 }
        return false
    }

    public mutating func attach(_ disk: SCSIDisk, id: Int) {
        targets[id] = disk
    }

    /// Removes and returns the disk at `id`. The guest must not be using it.
    @discardableResult
    public mutating func detach(id: Int) -> SCSIDisk? {
        defer { targets[id] = nil }
        return targets[id]
    }

    private func hasTarget(_ id: Int) -> Bool { targets[id] != nil || (id == Self.cdromID && cdrom != nil) }

    public mutating func reset() {
        fifo = []
        transferCount = 0
        transferCounter = 0
        command = 0
        statusBits = 0
        interruptStatus = 0
        sequenceStep = 0
        configuration = [0, 0, 0]
        dmaCommand = false
        disconnect()
        for index in targets.indices { targets[index]?.reset() }
        cdrom?.reset()
    }

    private mutating func disconnect() {
        connected = nil
        phase = nil
        dataIn = []
        dataOut = []
        dataOutExpected = 0
        pendingSelection = nil
    }

    public mutating func read(_ register: Int) -> UInt8 {
        let value = readRegister(register)
        if trace && register & 15 != 2 { print(String(format: "SCSI R%X -> %02X phase=%@ fifo=%d tc=%d", register & 15, value, String(describing: phase), fifo.count, transferCounter)) }
        return value
    }

    private mutating func readRegister(_ register: Int) -> UInt8 {
        switch register & 15 {
        case 0: return UInt8(truncatingIfNeeded: transferCounter)
        case 1: return UInt8(truncatingIfNeeded: transferCounter >> 8)
        case 2: return fifo.isEmpty ? 0 : fifo.removeFirst()
        case 3: return command
        case 4: return (interruptRequested ? 0x80 : 0) | statusBits | (phase?.rawValue ?? 0)
        case 5:
            let value = interruptStatus
            if interruptRequested {
                statusBits &= ~0x68 // gross error, parity, TCC
                interruptStatus = 0
                sequenceStep = 0
            }
            return value
        case 6: return sequenceStep
        case 7: return UInt8(fifo.count)
        case 8: return configuration[0]
        case 0xB: return configuration[1]
        case 0xC: return configuration[2]
        default: return 0
        }
    }

    public mutating func write(_ value: UInt8, to register: Int) throws {
        if trace { print(String(format: "SCSI W%X <- %02X phase=%@ fifo=%d", register & 15, value, String(describing: phase), fifo.count)) }
        switch register & 15 {
        case 0: transferCount = (transferCount & 0xFF00) | UInt32(value)
        case 1: transferCount = (transferCount & 0x00FF) | UInt32(value) << 8
        case 2:
            if fifo.count < 16 { fifo.append(value) }
            try continuePendingSelection()
        case 3: try start(value)
        case 4: busID = Int(value & 7)
        case 8: configuration[0] = value
        case 0xB: configuration[1] = value
        case 0xC: configuration[2] = value
        default: break // timeout, sync period/offset, clock, test, FIFO align
        }
    }

    private mutating func start(_ value: UInt8) throws {
        command = value
        let code = value & 0x7F
        dmaCommand = value & 0x80 != 0
        if dmaCommand {
            transferCounter = transferCount == 0 ? 0x1_0000 : transferCount
            statusBits &= ~0x10
        } else {
            transferCounter = 0
        }
        let group = code >> 4
        if (group == 1 && connected == nil) || (group == 4 && connected != nil) || group == 2 || group >= 5
            || (group == 0 && code > 3) {
            interruptStatus |= 0x40
            return
        }
        switch code {
        case 0x00: break
        case 0x01: fifo = []
        case 0x02:
            let saved = (targets, cdrom)
            reset()
            (targets, cdrom) = saved
        case 0x03:
            disconnect()
            if configuration[0] & 0x40 == 0 { interruptStatus |= 0x80 }
        case 0x41, 0x42, 0x43, 0x46:
            sequenceStep = 0
            pendingSelection = (atn: code != 0x41, stop: code == 0x43)
            selectionBytes = []
            try continuePendingSelection()
        case 0x44: break
        case 0x45: interruptStatus |= 0x08
        case 0x10: try transferInformation()
        case 0x11:
            if phase == .status {
                fifo.append(targetStatus)
                fifo.append(0) // COMMAND COMPLETE
                phase = .messageIn
                interruptStatus |= 0x08
            } else {
                interruptStatus |= 0x10
            }
        case 0x12:
            // The target disconnects after COMMAND COMPLETE is accepted.
            disconnect()
            sequenceStep = 2
            interruptStatus |= 0x20
        case 0x18:
            if phase == .dataIn { dataIn = [] }
            if phase == .dataOut { dataOut += Array(repeating: 0, count: max(0, dataOutExpected - dataOut.count)) }
            try advanceDataPhase()
            interruptStatus |= 0x08
        case 0x1A, 0x1B: break // ATN has no effect on the transaction-level target
        default: interruptStatus |= 0x40
        }
    }

    /// Selection completes once the identify message (with ATN) and the whole CDB are in
    /// the FIFO; DMA selections fill it through `writeDMA`.
    private mutating func continuePendingSelection() throws {
        guard let selection = pendingSelection else { return }
        guard hasTarget(busID) else {
            pendingSelection = nil
            interruptStatus |= 0x20 // selection timeout: disconnect
            return
        }
        let messageBytes = selection.atn ? 1 : 0
        if selection.stop {
            guard fifo.count >= 1 else { return }
            fifo.removeFirst()
            pendingSelection = nil
            connected = busID
            phase = .command
            sequenceStep = 1
            interruptStatus |= 0x18
            return
        }
        // The chip sends identify/CDB bytes to the target as soon as they reach the FIFO
        // (MAME DISC_SEL_WAIT_REQ/SEND_BYTE), so the FIFO drains while the driver feeds it
        // byte by byte; the last byte may arrive through the DMA port.
        sequenceStep = 1
        selectionBytes += fifo
        fifo = []
        phase = selection.atn && selectionBytes.isEmpty ? .messageOut : .command
        guard selectionBytes.count > messageBytes else { return }
        let length = SCSIDisk.commandLength(selectionBytes[messageBytes])
        guard selectionBytes.count >= messageBytes + length else { return }
        let cdb = Array(selectionBytes[messageBytes..<(messageBytes + length)])
        fifo = Array(selectionBytes.dropFirst(messageBytes + length))
        selectionBytes = []
        pendingSelection = nil
        connected = busID
        if dmaCommand { statusBits |= 0x10 }
        try execute(cdb)
        sequenceStep = 4
        interruptStatus |= 0x18
    }

    private mutating func execute(_ cdb: [UInt8]) throws {
        guard let id = connected, hasTarget(id) else { return }
        let response = targets[id] != nil ? targets[id]!.execute(cdb) : cdrom!.execute(cdb)
        if trace { print("SCSI CDB id=\(id) \(cdb.map { String(format: "%02X", $0) }.joined(separator: " ")) -> status \(response.status) in \(response.data.count) out \(response.dataOutCount)") }
        targetStatus = response.status
        dataIn = response.data[...]
        dataOutExpected = response.dataOutCount
        dataOut = []
        phase = !dataIn.isEmpty ? .dataIn : dataOutExpected > 0 ? .dataOut : .status
    }

    private mutating func advanceDataPhase() throws {
        if phase == .dataIn && dataIn.isEmpty && fifo.isEmpty { phase = .status }
        if phase == .dataOut && dataOut.count >= dataOutExpected {
            // Written in place: a copy of the target would share the image and force the
            // whole of it to be duplicated on every write.
            guard let id = connected, hasTarget(id) else { return }
            let written = Array(dataOut.prefix(dataOutExpected))
            let response = targets[id] != nil ? try targets[id]!.completeWrite(written) : cdrom!.completeWrite(written)
            targetStatus = response.status
            dataOut = []
            phase = .status
        }
    }

    private mutating func transferInformation() throws {
        switch phase {
        case .dataIn:
            if dmaCommand {
                // Asynchronous data-in: the counter decrements as bytes enter the FIFO
                // (MAME RECV_WAIT_SETTLE); the host drains it through the DMA port.
                fillFIFO()
                finishDMAIfDrained()
                return
            }
            if let byte = dataIn.popFirst() { fifo.append(byte) }
            if dataIn.isEmpty { phase = .status }
            interruptStatus |= 0x10
        case .dataOut:
            if dmaCommand { return }
            dataOut += fifo
            fifo = []
            try advanceDataPhase()
            interruptStatus |= 0x10
        case .command:
            let length = fifo.isEmpty ? 6 : SCSIDisk.commandLength(fifo[0])
            let cdb = Array(fifo.prefix(length))
            fifo.removeFirst(min(length, fifo.count))
            try execute(cdb)
            interruptStatus |= 0x10
        case .status:
            fifo.append(targetStatus)
            phase = .messageIn
            interruptStatus |= 0x10
        case .messageIn:
            fifo.append(0)
            interruptStatus |= 0x08
        case .messageOut:
            fifo = []
            phase = .command
            interruptStatus |= 0x10
        case nil:
            interruptStatus |= 0x40
        }
    }

    private mutating func fillFIFO() {
        while dmaCommand, phase == .dataIn, transferCounter > 0, fifo.count < 16, let byte = dataIn.popFirst() {
            fifo.append(byte)
            transferCounter -= 1
            if transferCounter == 0 { statusBits |= 0x10 }
        }
    }

    /// Bus service once the counter expired (or the target left data-in) and the FIFO is empty.
    private mutating func finishDMAIfDrained() {
        guard dmaCommand, phase == .dataIn, fifo.isEmpty, transferCounter == 0 || dataIn.isEmpty else { return }
        if dataIn.isEmpty { phase = .status }
        dmaCommand = false
        interruptStatus |= 0x10
    }

    /// Pseudo-DMA read of one data-in byte from the FIFO.
    public mutating func readDMA() -> UInt8 {
        let byte = fifo.isEmpty ? 0 : fifo.removeFirst()
        fillFIFO()
        finishDMAIfDrained()
        return byte
    }

    /// Pseudo-DMA write: CDB bytes during a DMA selection, or data-out bytes.
    public mutating func writeDMA(_ value: UInt8) throws {
        if pendingSelection != nil {
            fifo.append(value)
            if transferCounter > 0 { transferCounter -= 1 }
            return try continuePendingSelection()
        }
        guard phase == .dataOut, transferCounter > 0 else { return }
        dataOut.append(value)
        transferCounter -= 1
        if dataOut.count >= dataOutExpected { try advanceDataPhase() }
        if transferCounter == 0 || phase != .dataOut {
            statusBits |= 0x10
            interruptStatus |= 0x10
        }
    }
}
