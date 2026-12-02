import Testing
import MacClassicCore

@Test func scsiEmptyBusAndOutputRegisters() throws {
    var scsi = NCR53C80()
    #expect(scsi.read(.busStatus) == 0)
    #expect(scsi.read(.busAndStatus) == 8)
    try scsi.write(0xA5, to: .data)
    #expect(scsi.read(.data) == 0)
    try scsi.write(1, to: .initiatorCommand)
    #expect(scsi.read(.data) == 0xA5)
    try scsi.write(0xFF, to: .targetCommand)
    #expect(scsi.read(.targetCommand) == 0x7F)
    #expect(scsi.read(.data) == 0)
    #expect(scsi.read(.busAndStatus) == 0)
    try scsi.write(0x1E, to: .initiatorCommand)
    #expect(scsi.read(.busStatus) == 0x42) // initiator BSY and SEL, no target REQ
    #expect(scsi.read(.busAndStatus) == 3) // ATN and ACK
    #expect(scsi.read(.inputData) == 0)
    try scsi.write(0x80, to: .busStatus)
    #expect(scsi.selectEnable == 0x80)
}

@Test func scsiResetInterruptAcknowledgementAndBusyMonitoring() throws {
    var scsi = NCR53C80()
    try scsi.write(0x55, to: .data)
    try scsi.write(0x80, to: .initiatorCommand)
    #expect(scsi.outputData == 0)
    #expect(scsi.interruptRequested)
    #expect(scsi.read(.busStatus) == 0x80)
    #expect(scsi.read(.busAndStatus) == 0x18)
    #expect(scsi.read(.resetParityInterrupt) == 0)
    try scsi.write(0x80, to: .initiatorCommand)
    #expect(!scsi.interruptRequested) // holding RST is not another edge
    try scsi.write(8, to: .initiatorCommand)
    try scsi.write(4, to: .mode)
    try scsi.write(0, to: .initiatorCommand)
    #expect(scsi.read(.busAndStatus) == 0x1C)
    _ = scsi.read(.resetParityInterrupt)
    #expect(scsi.read(.busAndStatus) == 8)
    scsi.reset()
    #expect(scsi == NCR53C80())
}

@Test func scsiUnsupportedOperationsAreExplicitAndDoNotChangeMode() throws {
    var scsi = NCR53C80()
    try scsi.write(0x80, to: .data)
    try scsi.write(1, to: .mode)
    #expect(scsi.read(.initiatorCommand) & 0x40 != 0)
    #expect(scsi.read(.busStatus) & 0x40 != 0)
    #expect(scsi.read(.data) == 0x80)
    try scsi.write(0, to: .mode)
    #expect(throws: NCR53C80.UnsupportedOperation.targetMode) { try scsi.write(0x40, to: .mode) }
    #expect(throws: NCR53C80.UnsupportedOperation.blockDMA) { try scsi.write(0x80, to: .mode) }
    #expect(throws: NCR53C80.UnsupportedOperation.testMode) { try scsi.write(0x40, to: .initiatorCommand) }
    #expect(scsi.mode == 0 && scsi.initiatorCommand == 0)
    try scsi.write(0, to: .busAndStatus) // disabled DMA start is harmless
    try scsi.write(2, to: .mode)
    try scsi.write(0, to: .busAndStatus)
    #expect(throws: NCR53C80.UnsupportedOperation.dmaTransfer) { try scsi.writeDMA(0) }
    try scsi.write(0, to: .resetParityInterrupt)
    #expect(throws: NCR53C80.UnsupportedOperation.dmaTransfer) { try scsi.readDMA() }
}

private func selectDisk(_ scsi: inout NCR53C80) throws {
    try scsi.write(0x80, to: .data)
    try scsi.write(1, to: .mode)
    try scsi.write(0x0D, to: .initiatorCommand)
    try scsi.write(0, to: .mode)
    try scsi.write(0x81, to: .data)
    try scsi.write(5, to: .initiatorCommand)
    #expect(scsi.read(.busStatus) & 0x40 != 0)
    try scsi.write(1, to: .initiatorCommand)
    #expect(scsi.read(.busStatus) == 0x68)
    try scsi.write(2, to: .targetCommand)
}

@Test func scsiPIOReadAndCompletion() throws {
    var scsi = NCR53C80()
    let image = (0..<512).map { UInt8(truncatingIfNeeded: $0) }
    try scsi.attachDisk(image)
    try selectDisk(&scsi)
    for byte: UInt8 in [8, 0, 0, 0, 1, 0] {
        try scsi.write(byte, to: .data)
        try scsi.write(0x11, to: .initiatorCommand)
        #expect(scsi.read(.busStatus) & 0x20 == 0)
        try scsi.write(1, to: .initiatorCommand)
    }
    try scsi.write(0, to: .initiatorCommand)
    try scsi.write(1, to: .targetCommand)
    for byte in image {
        #expect(scsi.read(.data) == byte)
        #expect(scsi.read(.data) == byte) // observation does not acknowledge
        try scsi.write(0x10, to: .initiatorCommand)
        #expect(scsi.read(.inputData) == byte)
        try scsi.write(0, to: .initiatorCommand)
    }
    #expect(scsi.read(.busStatus) == 0x6C)
    for phase: UInt8 in [3, 7] {
        try scsi.write(phase, to: .targetCommand)
        #expect(scsi.read(.data) == 0)
        try scsi.write(0x10, to: .initiatorCommand)
        try scsi.write(0, to: .initiatorCommand)
    }
    #expect(scsi.read(.busStatus) == 0)
    #expect(scsi.disk?.bytesRead == 512)
    scsi.reset()
    #expect(scsi.disk?.blockCount == 1)
    try selectDisk(&scsi)
}

@Test func scsiPseudoDMATransfersAndLaneIsolation() throws {
    var bus = try MacintoshBus(rom: scsiROM())
    let image = (0..<512).map { UInt8(truncatingIfNeeded: $0) }
    try bus.scsi.attachDisk(image)
    try selectDisk(&bus.scsi)
    try bus.scsi.write(2, to: .mode)
    try bus.scsi.write(0, to: .busAndStatus)
    for byte: UInt8 in [8, 0, 0, 0, 1, 0] {
        #expect(bus.scsi.read(.busAndStatus) & 0x40 != 0)
        try bus.writeByte(byte, at: 0x580200)
    }
    #expect(bus.scsi.interruptRequested)
    #expect(bus.scsi.read(.busAndStatus) & 0x48 == 0)
    _ = bus.scsi.read(.resetParityInterrupt)
    try bus.scsi.write(0, to: .initiatorCommand)
    try bus.scsi.write(1, to: .targetCommand)
    try bus.scsi.write(0, to: .resetParityInterrupt)
    for byte in image {
        #expect(try bus.readByte(at: 0x580261) == 0)
        #expect(try bus.readWord(at: 0x580260) == UInt16(byte) << 8)
    }
    #expect(bus.scsi.read(.busStatus) == 0x6C)
    #expect(throws: NCR53C80.UnsupportedOperation.dmaTransfer) { try bus.scsi.readDMA() }
    try bus.scsi.write(3, to: .targetCommand)
    #expect(try bus.scsi.readDMA() == 0)
    try bus.scsi.write(7, to: .targetCommand)
    #expect(try bus.scsi.readDMA() == 0)
    #expect(bus.scsi.read(.busStatus) == 0)
    bus.resetDevices()
    #expect(bus.scsi.disk?.blockCount == 1)
}

private func scsiROM() -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    func put(_ words: [UInt16], at offset: Int) {
        for (index, word) in words.enumerated() {
            bytes[offset + index * 2] = UInt8(word >> 8)
            bytes[offset + index * 2 + 1] = UInt8(truncatingIfNeeded: word)
        }
    }
    put([0, 0x2000, 0x0040, 0x0100], at: 0)
    put([0x4E72, 0x2000], at: 0x100) // STOP with interrupts enabled
    put([0x7E02, 0x4E72, 0x2700], at: 0x200) // level 2: MOVEQ #2,D7; STOP
    put([0x7E01, 0x4E72, 0x2700], at: 0x300) // level 1: MOVEQ #1,D7; STOP
    return bytes
}

@Test func scsiBusDecodingLanesMirrorsAndReset() throws {
    var bus = try MacintoshBus(rom: scsiROM())
    #expect(try bus.readByte(at: 0x5FEF10) == 0) // actual ROM's first SCSI access
    try bus.writeByte(0x12, at: 0x580021)
    #expect(try bus.readByte(at: 0xFF5FFF20) == 0x12)
    #expect(try bus.readByte(at: 0x580021) == 0)
    #expect(try bus.readWord(at: 0x580020) == 0x1200)
    try bus.writeWord(0x1002, at: 0x580020)
    #expect(bus.scsi.mode == 0x10) // lower lane must not perform a second write
    try bus.writeByte(0x80, at: 0x580010)
    #expect(bus.scsi.interruptRequested)
    #expect(try bus.readWord(at: 0x580070) == 0)
    #expect(!bus.scsi.interruptRequested)
    #expect(bus.overlayEnabled)
    bus.resetDevices()
    #expect(bus.scsi == idleController)
    #expect(!bus.scsiInterruptEnabled)
}

@Test func scsiPseudoDMAAliasesFailWithoutInventingData() throws {
    var bus = try MacintoshBus(rom: scsiROM())
    #expect(throws: NCR53C80.UnsupportedOperation.dmaTransfer) {
        try bus.readByte(at: 0x580260)
    }
    #expect(throws: NCR53C80.UnsupportedOperation.dmaTransfer) {
        try bus.writeWord(0x1234, at: 0x580200)
    }
    #expect(try bus.readByte(at: 0x580060) == 0)
    try bus.writeByte(0x12, at: 0x580220) // A9 does not turn mode writes into DMA
    #expect(bus.scsi.mode == 0x12)
}

@Test func scsiGateWakesStoppedCPUAtLevel2BeforeVIA() throws {
    var machine = try MacintoshClassic(rom: scsiROM())
    try machine.bus.writeLong(0x400200, at: 26 * 4)
    try machine.bus.writeLong(0x400300, at: 25 * 4)
    try machine.step()
    #expect(machine.cpu.isStopped)
    try machine.bus.scsi.write(0x80, to: .initiatorCommand)
    try machine.step()
    #expect(machine.cpu.isStopped) // input PB6 does not enable IRQ
    machine.bus.via.write(0x40, to: .orb)
    machine.bus.via.write(0x40, to: .ddrb)
    try machine.step()
    #expect(machine.cpu.isStopped) // output-high masks IRQ
    machine.bus.via.write(0, to: .orb)
    machine.bus.via.write(0x82, to: .ier)
    machine.bus.via.setLine(.ca1, high: false)
    #expect(try machine.step() == MacintoshClassic.stoppedStepClocks + 44)
    #expect(machine.cpu.programCounter == 0x400200)
    #expect(machine.cpu.statusRegister & 0x0700 == 0x0200)
    #expect(try machine.bus.readWord(at: 0x1FFA) == 0x2000)
    #expect(try machine.bus.readLong(at: 0x1FFC) == 0x400104)
    try machine.step()
    #expect(machine.cpu[data: 7] == 2)
    try machine.reset()
    #expect(machine.bus.scsi == idleController)
    #expect(!machine.bus.scsiInterruptEnabled)
}

/// The controller as a reset leaves it on the Classic's bus: nothing in progress, and the
/// CD-ROM drive, which a reset does not remove, empty.
private var idleController: NCR53C80 {
    var scsi = NCR53C80()
    scsi.cdrom = SCSICDROM()
    return scsi
}
