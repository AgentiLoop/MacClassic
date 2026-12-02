import Testing
import MacClassicCore

@Test func parameterRAMRestoresAllBytesAndRejectsInvalidLength() throws {
    let bytes = (0..<256).map { UInt8($0) ^ 0xA5 }
    var classic = try MacintoshClassic(rom: [UInt8](repeating: 0, count: MacintoshBus.romSize))
    classic.parameterRAM = bytes
    #expect(classic.parameterRAM == bytes)
    classic.parameterRAM = [1, 2, 3]
    #expect(classic.parameterRAM == bytes)
    try classic.reset()
    #expect(classic.parameterRAM == bytes)
    var quadra = try Quadra700(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    quadra.parameterRAM = bytes
    #expect(quadra.parameterRAM == bytes)
    quadra.parameterRAM = []
    #expect(quadra.parameterRAM == bytes)
    try quadra.reset()
    #expect(quadra.parameterRAM == bytes)
}

private struct PRAMHost {
    var bus = try! MacintoshBus(rom: [UInt8](repeating: 0, count: MacintoshBus.romSize))
    let port: UInt32 = 0xEFE1FE
    let direction: UInt32 = 0xEFE5FE

    mutating func begin() throws {
        try bus.writeByte(7, at: port)
        try bus.writeByte(7, at: direction)
        try bus.writeByte(3, at: port)
    }

    mutating func send(_ byte: UInt8) throws {
        for bit in (0..<8).reversed() {
            let data = (byte >> bit) & 1
            try bus.writeByte(2 | data, at: port)
            try bus.writeByte(data, at: port)
        }
    }

    mutating func write(_ command: [UInt8]) throws {
        try begin()
        for byte in command { try send(byte) }
        try bus.writeByte(7, at: port)
    }

    mutating func read(_ command: [UInt8]) throws -> UInt8 {
        try begin()
        for byte in command { try send(byte) }
        try bus.writeByte(6, at: direction)
        var result: UInt8 = 0
        for _ in 0..<8 {
            try bus.writeByte(2, at: port)
            try bus.writeByte(0, at: port)
            result = (result << 1) | (try bus.readByte(at: port) & 1)
        }
        try bus.writeByte(7, at: port)
        return result
    }

    func extended(_ address: Int, read: Bool) -> [UInt8] {
        [UInt8(0x38 | (read ? 0x80 : 0) | (address >> 5)), UInt8((address & 31) << 2)]
    }
}

@Test func alertSelectionPRAMRoundTripAndReset() throws {
    var host = PRAMHost()
    for sound: UInt8 in [5, 7, 8, 9] {
        try host.write(host.extended(0x7C, read: false) + [0])
        try host.write(host.extended(0x7D, read: false) + [sound])
        #expect(try host.read(host.extended(0x7C, read: true)) == 0)
        #expect(try host.read(host.extended(0x7D, read: true)) == sound)
    }
    host.bus.resetDevices()
    #expect(try host.read(host.extended(0x7D, read: true)) == 9)
}

@Test func pramAddressingProtectionAndAbort() throws {
    var host = PRAMHost()
    for address in 0..<256 {
        try host.write(host.extended(address, read: false) + [UInt8(address) ^ 0xA5])
    }
    for address in 0..<256 {
        #expect(try host.read(host.extended(address, read: true)) == UInt8(address) ^ 0xA5)
    }
    // Legacy registers 16–31 and 8–11 are the cells at the same extended addresses,
    // leaving the ROM's validity signature at extended $0C–$0F untouched.
    try host.write([0x41, 0xB6])
    #expect(try host.read([0xC1]) == 0xB6)
    #expect(try host.read(host.extended(16, read: true)) == 0xB6)
    try host.write([0x21, 0x73])
    #expect(try host.read(host.extended(8, read: true)) == 0x73)
    for address in 12..<16 {
        #expect(try host.read(host.extended(address, read: true)) == UInt8(address) ^ 0xA5)
    }
    try host.write([0x7D, 0x5A]) // register 31
    #expect(try host.read(host.extended(31, read: true)) == 0x5A)
    #expect(try host.read(host.extended(0, read: true)) == 0xA5)
    try host.write([0x35, 0x80])
    try host.write([0x41, 0x12])
    #expect(try host.read([0xC1]) == 0xB6)
    try host.write([0x35, 0])
    try host.begin()
    try host.send(0x41) // Abort before data arrives.
    try host.write([0x41, 0x34])
    #expect(try host.read([0xC1]) == 0x34)
}
@Test func pramDDRClockEdgesAndPortIsolation() throws {
    var host = PRAMHost()
    try host.begin()
    // Hold ORB clock low; changing DDRB drives or releases the clock pin.
    // Word writes must use the upper byte, including at a mirrored VIA address.
    for byte: UInt8 in [0x41, 0xA5] {
        for bit in (0..<8).reversed() {
            try host.bus.writeWord(0x0500, at: host.direction)
            try host.bus.writeWord(UInt16((byte >> bit) & 1) << 8, at: host.port)
            try host.bus.writeWord(0x0700, at: host.direction)
        }
    }
    try host.bus.writeByte(7, at: host.port)
    #expect(try host.read([0xC1]) == 0xA5)
    #expect(host.bus.via.inputB & 0x08 == 0x08)
    #expect(host.bus.via.directionB & 0xF8 == 0)

    // With CE undriven, ORB transitions must not start an RTC transfer.
    try host.bus.writeByte(3, at: host.direction)
    try host.send(0x41)
    try host.send(0x00)
    #expect(try host.read([0xC1]) == 0xA5)
}

@Test func pramResetAbortsTransferAndPreservesProtection() throws {
    var host = PRAMHost()
    try host.write([0x41, 0xFF])
    try host.begin()
    try host.send(0xC1)
    try host.bus.writeByte(6, at: host.direction)
    try host.bus.writeByte(2, at: host.port)
    try host.bus.writeByte(0, at: host.port)
    #expect(try host.bus.readByte(at: host.port) & 1 == 1)
    host.bus.resetDevices()
    #expect(try host.bus.readByte(at: host.port) & 1 == 0)
    #expect(try host.read([0xC1]) == 0xFF)

    try host.begin()
    try host.send(0x41)
    for _ in 0..<4 {
        try host.bus.writeByte(2, at: host.port)
        try host.bus.writeByte(0, at: host.port)
    }
    host.bus.resetDevices()
    #expect(try host.read([0xC1]) == 0xFF)
    try host.write([0x35, 0x80])
    host.bus.resetDevices()
    try host.write([0x41, 0])
    #expect(try host.read([0xC1]) == 0xFF)
    try host.write([0x35, 0])
    try host.write([0x41, 0x12])
    #expect(try host.read([0xC1]) == 0x12)
}
