import Foundation
import M68K
import Testing
@testable import MacClassicCore

@Test func videoModeGeometryAndDefaultROM() throws {
    #expect(ClassicVideoMode.classic.width == 512)
    #expect(ClassicVideoMode.classic.height == 342)
    #expect(ClassicVideoMode.classic.bytesPerRow == 64)
    #expect(ClassicVideoMode.experimental800x600.width == 800)
    #expect(ClassicVideoMode.experimental800x600.height == 600)

    #expect(ClassicVideoMode(rawValue: "1024x768") == .experimental1024x768)
    #expect(ClassicVideoMode.experimental1024x768.width == 1024)
    #expect(ClassicVideoMode.experimental1024x768.height == 768)
    #expect(ClassicVideoMode.experimental1024x768.bytesPerRow == 128)
    #expect(ClassicVideoMode.experimental1024x768.byteCount == 98_304)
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
        let helperEnd = ClassicVideoMode.setupBase + UInt32(ClassicVideoMode.setupCode.count)
        #expect(throws: MacintoshBusError.unmappedRead(helperEnd)) { try bus.readByte(at: helperEnd) }
        bus.resetDevices()
        #expect(bus.overlayEnabled)
        #expect(bus.screenPixels() == pixels)
        #expect(try bus.readLong(at: 0x54EA60) == 0x12345678)
        #expect(try bus.readByte(at: 0x580001) == 0) // SCSI, not video memory.
    }

    @Test func largeModePatchesAndCursorHelpers() throws {
        let original = try rom()
        var bus = try MacintoshBus(rom: original, videoMode: .experimental1024x768)
        #expect(try rom() == original)
        for offset: UInt32 in [1490, 4272, 4528, 4568, 4586] {
            #expect(try bus.readWord(at: 0x400000 + offset) == 128)
        }
        for offset: UInt32 in [1546, 2252, 4264, 102054, 102298, 102324] {
            #expect(try bus.readWord(at: 0x400000 + offset) == 768)
        }
        for offset: UInt32 in [1550, 2254, 4268, 102304] {
            #expect(try bus.readWord(at: 0x400000 + offset) == 1024)
        }
        #expect(try bus.readLong(at: 0x400000 + 4276) == 98_304)
        #expect(try bus.readWord(at: 0x400000 + 101886) == 0x4EB9)
        #expect(try bus.readLong(at: 0x400000 + 101888) == 0x53000A)
        #expect(try bus.readWord(at: 0x400000 + 102084) == 0x4EB9)
        #expect(try bus.readLong(at: 0x400000 + 102086) == 0x530016)
        // A low-memory write releases the bus's boot overlay before helper execution.
        try bus.writeByte(0, at: 0x10000)
        #expect(!bus.overlayEnabled)
        var cpu = MC68000()
        cpu.stopsOnIllegalInstruction = true
        cpu.stopsOnAddressError = true
        cpu.supervisorStackPointer = 0x10000
        cpu.programCounter = 0x400000 + 101886
        cpu[data: 0] = 0xFFFFFFFF
        for _ in 0..<4 { try cpu.step(memory: &bus) }
        #expect(cpu.programCounter == 0x400000 + 101892)
        #expect(cpu.supervisorStackPointer == 0x10000)
        #expect(cpu[address: 0] == 0x088C)
        #expect(cpu[data: 0] == 128)
        // Execute the displaced row store and advance; stride must be +128, not -128.
        cpu[address: 1] = 0x540000
        try bus.writeLong(0x12345678, at: 0x088C)
        try cpu.step(memory: &bus)
        try cpu.step(memory: &bus)
        #expect(try bus.readLong(at: 0x540000) == 0x12345678)
        #expect(cpu[address: 1] == 0x540080)
        cpu.programCounter = 0x400000 + 102084
        cpu[data: 5] = 0xFFFFFFFF
        cpu[data: 1] = 767
        cpu[address: 1] = 0x540000
        for _ in 0..<5 { try cpu.step(memory: &bus) }
        #expect(cpu.programCounter == 0x400000 + 102090)
        #expect(cpu.supervisorStackPointer == 0x10000)
        #expect(cpu[data: 5] == 128)
        #expect(cpu[data: 1] == 767 * 128)
        #expect(cpu[address: 1] == 0x540000 + 767 * 128)
    }

    @Test func largeModeFramebufferCorners() throws {
        var bus = try MacintoshBus(rom: rom(), videoMode: .experimental1024x768)
        #expect(bus.displayWidth == 1024 && bus.displayHeight == 768)
        for (offset, byte): (UInt32, UInt8) in [(0, 0x80), (127, 1), (128, 0x80),
                                                (767 * 128, 0x80), (98_303, 1)] {
            try bus.writeByte(byte, at: 0x540000 + offset)
        }
        try bus.writeLong(0x12345678, at: 0x558000)
        #expect(try bus.readLong(at: 0x558000) == 0x12345678)
        let pixels = bus.screenPixels()
        #expect(pixels.count == 786_432)
        #expect(pixels.enumerated().filter { $0.element == 0 }.map(\.offset) == [0, 1023, 1024, 785408, 786431])
        bus.resetDevices()
        #expect(bus.screenPixels() == pixels)
    }

    @Test func rasterAndAudioClocksAreIndependentOfDesktopSize() throws {
        let original = try rom()
        // Startup paths differ because only the experimental ROM skips its checksum.
        for mode: ClassicVideoMode in [.classic, .experimental800x600, .experimental1024x768] {
            var machine = try MacintoshClassic(rom: original, videoMode: mode)
            for _ in 0..<1000 { try machine.step() }
            let clocks = Int(machine.elapsedClocks)
            #expect(machine.drainAudio().count == clocks / MacintoshClassic.clocksPerScanline)
            #expect(machine.isVerticalBlank == (clocks % MacintoshClassic.clocksPerFrame < MacintoshClassic.verticalBlankClocks))
        }
    }
}
