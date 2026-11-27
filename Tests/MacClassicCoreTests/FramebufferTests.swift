import Testing
import MacClassicCore

@Test func framebufferBitOrderRowsAndBounds() throws {
    var bus = try MacintoshBus(rom: [UInt8](repeating: 0xFF, count: MacintoshBus.romSize))
    #expect(bus.screenBase == 0x3FA700)
    #expect(bus.screenPixels().count == 512 * 342)
    #expect(bus.screenPixels().allSatisfy { $0 == 255 })
    try bus.writeWord(0x8001, at: bus.screenBase)
    try bus.writeByte(0x01, at: bus.screenBase + 63)
    try bus.writeByte(0x80, at: bus.screenBase + 64)
    try bus.writeByte(0x01, at: bus.screenBase + 512 * 342 / 8 - 1)
    try bus.writeByte(0xFF, at: bus.screenBase - 1)
    try bus.writeByte(0xFF, at: bus.screenBase + 512 * 342 / 8)
    let pixels = bus.screenPixels()
    #expect(pixels.enumerated().filter { $0.element == 0 }.map(\.offset) == [0, 15, 511, 512, 512 * 342 - 1])
}

@Test func framebufferBankSelectionThroughVIAAndReset() throws {
    var bus = try MacintoshBus(rom: [UInt8](repeating: 0xFF, count: MacintoshBus.romSize))
    try bus.writeByte(0x80, at: 0x3FA700)
    try bus.writeByte(0x40, at: 0x3F2700)
    try bus.writeByte(0, at: 0xE80200) // ORA low, PA6 still input: assumed pulled high.
    #expect(bus.screenBase == 0x3FA700)
    try bus.writeByte(0x40, at: 0xE80600) // DDRA drives PA6 low: alternate bank.
    #expect(bus.screenBase == 0x3F2700)
    #expect(Array(bus.screenPixels().prefix(2)) == [255, 0])
    try bus.writeByte(0x40, at: 0xE81E00) // ORA without handshake selects main.
    #expect(bus.screenBase == 0x3FA700)
    #expect(Array(bus.screenPixels().prefix(2)) == [0, 255])
    try bus.writeByte(0, at: 0xE80200)
    bus.resetDevices()
    #expect(bus.overlayEnabled)
    #expect(bus.screenBase == 0x3FA700)
    #expect(try bus.readByte(at: bus.screenBase) == 0xFF) // CPU sees ROM, video sees preserved RAM.
    let before = bus
    #expect(Array(bus.screenPixels().prefix(2)) == [0, 255])
    #expect(bus.via == before.via)
    #expect(bus.overlayEnabled == before.overlayEnabled)
}
