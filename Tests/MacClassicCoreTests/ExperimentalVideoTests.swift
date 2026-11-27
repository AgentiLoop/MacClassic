import Foundation
import Testing
@testable import MacClassicCore

@Test func videoModeGeometryAndDefaultROM() throws {
    #expect(ClassicVideoMode.classic.width == 512)
    #expect(ClassicVideoMode.classic.height == 342)
    #expect(ClassicVideoMode.classic.bytesPerRow == 64)
    #expect(ClassicVideoMode.experimental800x600.width == 800)
    #expect(ClassicVideoMode.experimental800x600.height == 600)
    #expect(ClassicVideoMode.experimental800x600.bytesPerRow == 100)
    #expect(ClassicVideoMode.experimental800x600.byteCount == 60_000)
    let original = [UInt8](repeating: 0xFF, count: MacintoshBus.romSize)
    #expect(try ClassicVideoMode.classic.prepareROM(original) == original)
    var bus = try MacintoshBus(rom: original)
    #expect(bus.videoMode == .classic)
    #expect(bus.displayWidth == 512 && bus.displayHeight == 342)
    #expect(throws: MacintoshBusError.unmappedRead(0x540000)) { try bus.readByte(at: 0x540000) }
    #expect(throws: MacintoshBusError.unmappedRead(0x530000)) { try bus.readByte(at: 0x530000) }
}

@Test func experimentalVideoRejectsUnsupportedROM() throws {
    var fake = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    fake.replaceSubrange(0..<4, with: [0xA4, 0x9F, 0x99, 0x14])
    #expect(throws: ClassicVideoMode.PatchError.unsupportedROM) {
        try MacintoshBus(rom: fake, videoMode: .experimental800x600)
    }
    #expect(throws: MacintoshBusError.invalidROMSize(4)) {
        try MacintoshBus(rom: [0xA4, 0x9F, 0x99, 0x14], videoMode: .experimental800x600)
    }
}

// Opt in with MACCLASSIC_TEST_ROM pointing to the unmodified A49F9914 ROM.
// No copyrighted ROM is embedded in these tests or required for the default suite.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MACCLASSIC_TEST_ROM"] != nil))
struct ExperimentalVideoROMTests {
    private func rom() throws -> [UInt8] {
        let path = try #require(ProcessInfo.processInfo.environment["MACCLASSIC_TEST_ROM"])
        return Array(try Data(contentsOf: URL(fileURLWithPath: path)))
    }

    @Test func patchesAreInMemoryAndValidated() throws {
        let original = try rom()
        var bus = try MacintoshBus(rom: original, videoMode: .experimental800x600)
        #expect(try rom() == original)
        #expect(try bus.readWord(at: 0x401C68) == 0x6008)
        #expect(try bus.readWord(at: 0x400000 + 1482) == 0x4EB9)
        #expect(try bus.readLong(at: 0x400000 + 1484) == 0x530000)
        for offset: UInt32 in [1490, 4272, 4528, 4568, 4586] {
            #expect(try bus.readWord(at: 0x400000 + offset) == 100)
        }
        for offset: UInt32 in [1546, 2252, 4264, 102054, 102298, 102324] {
            #expect(try bus.readWord(at: 0x400000 + offset) == 600)
        }
        for offset: UInt32 in [1550, 2254, 4268, 102304] {
            #expect(try bus.readWord(at: 0x400000 + offset) == 800)
        }
        #expect(try bus.readLong(at: 0x400000 + 4258) == 0x540000)
        #expect(try bus.readLong(at: 0x400000 + 4276) == 60_000)
        #expect(try bus.readWord(at: 0x400000 + 101890) == 0x7064)
        #expect(try bus.readWord(at: 0x400000 + 102084) == 0x7A64)
        var altered = original
        altered[altered.count - 1] ^= 1
        #expect(throws: ClassicVideoMode.PatchError.unsupportedROM) {
            try MacintoshBus(rom: altered, videoMode: .experimental800x600)
        }
        var classic = try MacintoshBus(rom: original)
        #expect(try classic.readWord(at: 0x401C68) == 0x4EFA)
    }

    @Test func aperturePixelsResetAndIsolation() throws {
        var bus = try MacintoshBus(rom: rom(), videoMode: .experimental800x600)
        #expect(bus.displayWidth == 800 && bus.displayHeight == 600)
        #expect(bus.screenBase == 0x540000)
        try bus.writeWord(0x8001, at: 0x540000)
        try bus.writeByte(1, at: 0x540063)
        try bus.writeByte(0x80, at: 0x540064)
        try bus.writeByte(1, at: 0x54EA5F)
        // QuickDraw performs a lookahead read immediately after the visible bitmap.
        try bus.writeLong(0x12345678, at: 0x54EA60)
        #expect(try bus.readLong(at: 0x54EA60) == 0x12345678)
        try bus.writeLong(0x89ABCDEF, at: 0xAB57FFFC)
        #expect(try bus.readLong(at: 0x57FFFC) == 0x89ABCDEF)
        #expect(bus.overlayEnabled)
        let pixels = bus.screenPixels()
        #expect(pixels.count == 480_000)
        #expect(pixels.enumerated().filter { $0.element == 0 }.map(\.offset) == [0, 15, 799, 800, 479999])
        try bus.writeByte(0xFF, at: 0x3FA700)
        try bus.writeByte(0xFF, at: 0x3F2700)
        try bus.writeByte(0x40, at: 0xE80600)
        try bus.writeByte(0, at: 0xE80200)
        #expect(bus.screenBase == 0x540000)
        #expect(bus.screenPixels() == pixels)
        let sound = bus.soundLevel(scanline: 0)
        try bus.writeByte(0xFF, at: 0x550000)
        #expect(bus.soundLevel(scanline: 0) == sound)
        for (offset, byte) in ClassicVideoMode.setupCode.enumerated() {
            let address = UInt32(offset) + 0x530000
            try bus.writeByte(0, at: address)
            #expect(try bus.readByte(at: address) == byte)
        }
        #expect(throws: MacintoshBusError.unmappedRead(0x53FFFF)) { try bus.readByte(at: 0x53FFFF) }
        #expect(throws: MacintoshBusError.unmappedRead(0x53000A)) { try bus.readByte(at: 0x53000A) }
        bus.resetDevices()
        #expect(bus.overlayEnabled)
        #expect(bus.screenPixels() == pixels)
        #expect(try bus.readLong(at: 0x54EA60) == 0x12345678)
        #expect(try bus.readByte(at: 0x580001) == 0) // SCSI, not video memory.
    }

    @Test func rasterAndAudioClocksAreIndependentOfDesktopSize() throws {
        let original = try rom()
        var classic = try MacintoshClassic(rom: original)
        var larger = try MacintoshClassic(rom: original, videoMode: .experimental800x600)
        // Startup paths differ because only the experimental ROM skips its checksum.
        // Both must still generate one audio sample per 352 CPU clocks.
        for _ in 0..<1000 {
            try classic.step()
            try larger.step()
        }
        for var machine in [classic, larger] {
            let clocks = Int(machine.elapsedClocks)
            #expect(machine.drainAudio().count == clocks / MacintoshClassic.clocksPerScanline)
            #expect(machine.isVerticalBlank == (clocks % MacintoshClassic.clocksPerFrame < MacintoshClassic.verticalBlankClocks))
        }
    }
}
