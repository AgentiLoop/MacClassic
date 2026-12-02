import Testing
import Foundation
@testable import MacClassicCore
@testable import M68K

@Test func quadraSoftPowerRequiresOutputDrivenLow() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    #expect(!bus.powerOffRequested)
    try bus.writeByte(0x42, at: 0x5000_2000)
    try bus.writeByte(0x99, at: 0x5000_2400)
    #expect(!bus.powerOffRequested)
    try bus.writeByte(0x9D, at: 0x5000_2400)
    #expect(bus.powerOffRequested)
    try bus.writeByte(0x46, at: 0x5000_2000)
    #expect(!bus.powerOffRequested)
}

@Test func quadra700WideAccessMatchesByteDecodeAtBoundaries() throws {
    let rom = (0..<Quadra700Bus.romSize).map { UInt8(truncatingIfNeeded: $0) }
    for contiguous in [false, true] {
        for overlay in [false, true] {
            var bus = try Quadra700Bus(rom: rom)
            if contiguous { try bus.writeLong(1, at: 0x5000_E000) }
            if !overlay { _ = try bus.readByte(at: 0x4000_0000) }
            let addresses: [UInt32] = [0, 1, 0xFFFFD, 0xFFFFE, 0xFFFFF, 0x100000,
                0x3FFFFD, 0x3FFFFF, 0x400000, 0x23FFFFC, 0x23FFFFE, 0x23FFFFF,
                0x4000000, 0x7FFFFFE, 0x40000000, 0x400FFFFC, 0x400FFFFE, 0x400FFFFF,
                0x4FFFFFFC, 0xF9000000, 0xF91FFFFC]
            for address in addresses {
                for size in [2, 4] {
                    var wide = bus, bytes = bus
                    let value: UInt32 = size == 2 ? 0xABCD : 0x1234ABCD
                    if size == 2 { try wide.writeWord(UInt16(value), at: address) }
                    else { try wide.writeLong(value, at: address) }
                    for index in 0..<size {
                        try bytes.writeByte(UInt8(truncatingIfNeeded: value >> (8 * (size - 1 - index))),
                                            at: address + UInt32(index))
                    }
                    let actual = size == 2 ? UInt32(try wide.readWord(at: address)) : try wide.readLong(at: address)
                    var expected: UInt32 = 0
                    for index in 0..<size { expected = expected << 8 | UInt32(try bytes.readByte(at: address + UInt32(index))) }
                    #expect(actual == expected)
                    #expect(wide.overlayEnabled == bytes.overlayEnabled)
                    for index in 0..<size {
                        #expect(try wide.readByte(at: address + UInt32(index)) == bytes.readByte(at: address + UInt32(index)))
                    }
                }
            }
        }
    }
}

@Test func quadra700ExperimentalMonitorSense() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    for drive: UInt32 in 0...7 {
        try bus.writeLong(drive, at: 0xF980_001C)
        #expect(try bus.readLong(at: 0xF980_001C) == 1)
    }
    bus.video.monitor = .rgb1024x768
    // The ROM extension reuses color two-page sense 0, inverted.
    for drive: UInt32 in 0...7 {
        try bus.writeLong(drive, at: 0xF980_001C)
        #expect(try bus.readLong(at: 0xF980_001C) == 7)
    }
}

@Test func quadra7001024IndexedFramebuffer() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    try bus.writeLong(256, at: 0xF980_0008) // 1024-byte rows
    try bus.writeLong(0x18, at: 0xF980_0220) // 8-bit indexed
    try bus.writeLong(0, at: 0xF980_0140)
    try bus.writeLong(1024, at: 0xF980_0144)
    try bus.writeLong(0, at: 0xF980_015C)
    try bus.writeLong(1536, at: 0xF980_0160)
    try bus.writeLong(0, at: 0xF980_0100)
    try bus.writeLong(255, at: 0xF980_0200)
    for c: UInt32 in [0x12, 0x34, 0x56] { try bus.writeLong(c, at: 0xF980_0210) }
    try bus.writeByte(255, at: DAFB.vramBase)
    try bus.writeByte(255, at: DAFB.vramBase + 1024 * 768 - 1)
    let frame = bus.video.frame()
    #expect(frame.width == 1024 && frame.height == 768)
    #expect(bus.video.bitsPerPixel == 8 && bus.video.rowBytes == 1024)
    #expect(frame.pixels.count == 1024 * 768)
    #expect(frame.pixels.first == 0x123456 && frame.pixels.last == 0x123456)
    #expect(frame.pixels[1] == 0)
}

@Test(arguments: [UInt32(0x00), 0x08, 0x10, 0x18, 0x1C, 0x1E])
func quadra700RGBARenderMatchesFrame(pixelControl: UInt32) throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    if pixelControl == 0x1E { bus.video.monitor = .rgb1024x768 } // x555 needs the extension
    try bus.writeLong(256, at: 0xF980_0008)
    try bus.writeLong(pixelControl, at: 0xF980_0220)
    try bus.writeLong(0, at: 0xF980_0140)
    try bus.writeLong(1024, at: 0xF980_0144)
    try bus.writeLong(0, at: 0xF980_015C)
    try bus.writeLong(1536, at: 0xF980_0160)
    try bus.writeLong(0, at: 0xF980_0100)
    try bus.writeLong(0, at: 0xF980_0200)
    for index in 0..<768 { try bus.writeLong(UInt32(index * 37 & 0xFF), at: 0xF980_0210) }
    var seed: UInt32 = 1
    for offset in stride(from: 0, to: bus.video.vramCapacity, by: 7) {
        seed = seed &* 1_103_515_245 &+ 12_345
        try bus.writeByte(UInt8(truncatingIfNeeded: seed >> 16), at: DAFB.vramBase + UInt32(offset))
    }
    let frame = bus.video.frame()
    var bytes: [UInt8] = []
    let size = bus.video.renderRGBA(into: &bytes)
    #expect(size.width == frame.width && size.height == frame.height && frame.width > 0)
    let expected: [UInt8] = frame.pixels.flatMap { (pixel: UInt32) -> [UInt8] in
        [UInt8(truncatingIfNeeded: pixel >> 16), UInt8(truncatingIfNeeded: pixel >> 8), UInt8(truncatingIfNeeded: pixel), 255]
    }
    #expect(bytes == expected)
}

@Test(arguments: [false, true]) func quadra700ROMSelects1024Monitor(thousands: Bool) throws {
    guard let path = ProcessInfo.processInfo.environment["MACCLASSIC_QUADRA_ROM"] else { return }
    let original = Array(try Data(contentsOf: URL(fileURLWithPath: path)))
    var machine = try Quadra700(rom: original, monitor: .rgb1024x768,
                               maximumColors: thousands ? .thousands : .millions)
    let maximumDepth = thousands ? 16 : 32
    // Indexed mode IDs and hardware parameter blocks must remain in their stock slots.
    #expect(Array(machine.bus.rom[0xF684C..<0xF6860]) == Array(original[0xF684C..<0xF6860]))
    #expect(Array(machine.bus.rom[0xF7BE8..<0xF7D08]) == Array(original[0xF7BE8..<0xF7D08]))
    #expect(machine.bus.rom[0xFA34C + 0x25] == maximumDepth)
    let checksum = stride(from: 4, to: original.count, by: 2).reduce(UInt32(0)) {
        $0 &+ (UInt32(machine.bus.rom[$1]) << 8 | UInt32(machine.bus.rom[$1 + 1]))
    }
    #expect(checksum == 0x420DBFF3)
    #expect(try Quadra700.prepareROM(original, monitor: .hiRes640x480) == original)
    for offset in [0xF91BA, 0xF974C, 0xF9C82, 0xFA0FE, 0xFA356] {
        #expect(Array(machine.bus.rom[offset..<offset + 8]) == [0, 0, 0, 0, 3, 0, 4, 0])
    }
    let disk = ProcessInfo.processInfo.environment["MACCLASSIC_QUADRA_DISK"]
    if let disk {
        machine.bus.scsi.attach(try SCSIDisk(image: Array(Data(contentsOf: URL(fileURLWithPath: disk)))), id: 0)
    }
    for _ in 0..<250_000_000 {
        try machine.step()
        if disk != nil {
            if machine.executedInstructions == 140_000_000 { machine.bus.adb.key(0x24, down: true) }
            if machine.executedInstructions == 141_000_000 { machine.bus.adb.key(0x24, down: false) }
            if machine.executedInstructions < 250_000_000 { continue }
        }
        if machine.executedInstructions % 100_000 == 0,
           machine.bus.video.displayEnabled, machine.bus.video.width == 1024,
           machine.bus.video.height == 768 {
            print("ROM selected 1024x768 at \(machine.executedInstructions) instructions; depth \(machine.bus.video.bitsPerPixel), row bytes \(machine.bus.video.rowBytes)")
            if disk != nil {
                // Exercise the guest Palette Manager, not a host-side pixelControl write.
                // Apple Universal Interfaces Palettes.h: SetDepth(gd, depth, 1, 1).
                // Check indexed redraws both before and after the selected direct-color mode.
                for depth in [2, 4, 8, maximumDepth, 4, 8, maximumDepth] {
                // Inject only at a Finder event call, never inside interrupted OS code.
                try runToGuestEventCall(&machine)
                let stack = machine.cpu[address: 7]
                let code = stack - 64
                let before = machine.cpu
                try withUnsafeMutablePointer(to: &machine.bus) { base in
                    var memory = MC68040TranslatingBus(base: base, cpu: before, supervisor: true)
                    let handle = try memory.readLong(at: 0x08A4)
                    try memory.writeWord(0xFFFF, at: stack - 2) // OSErr result
                    try memory.writeLong(handle, at: stack - 6)
                    try memory.writeWord(UInt16(depth), at: stack - 8)
                    try memory.writeWord(1, at: stack - 10)
                    try memory.writeWord(1, at: stack - 12)
                    for (index, word): (Int, UInt16) in [0x303C, 0x0A13, 0xAAA2].enumerated() {
                        try memory.writeWord(word, at: code + UInt32(index * 2))
                    }
                }
                machine.cpu[address: 7] = stack - 12
                machine.cpu.programCounter = code
                for _ in 0..<40_000_000 {
                    try machine.step()
                    if machine.cpu.programCounter == code + 6 { break }
                }
                #expect(machine.cpu.programCounter == code + 6)
                #expect(machine.bus.video.bitsPerPixel == depth)
                // Universal Interfaces Quickdraw.h: MainDevice at $08A4, gdRect at +34.
                let cpu = machine.cpu
                try withUnsafeMutablePointer(to: &machine.bus) { base in
                    var memory = MC68040TranslatingBus(base: base, cpu: cpu, supervisor: true)
                    let handle = try memory.readLong(at: 0x08A4)
                    let device = try memory.readLong(at: handle)
                    let bottom = try memory.readWord(at: device + 38)
                    let right = try memory.readWord(at: device + 40)
                    #expect(try memory.readWord(at: stack - 2) == 0)
                    let pixmapHandle = try memory.readLong(at: device + 22)
                    let pixmap = try memory.readLong(at: pixmapHandle)
                    #expect(try memory.readWord(at: pixmap + 32) == depth)
                    print("Guest GDevice bounds: \(right)x\(bottom)")
                    print("Guest SetDepth result: \(base.pointee.video.bitsPerPixel)bpp, result \(try memory.readWord(at: stack - 2)), PixMap \(try memory.readWord(at: pixmap + 32)), rowBytes \(try memory.readWord(at: pixmap + 4) & 0x3FFF), DAFB base \(base.pointee.video.base) stride \(base.pointee.video.rowBytes)")
                    #expect(bottom == 768 && right == 1024)
                }
                machine.cpu = before // Resume Finder at its event call.
                if depth <= 8 {
                    for _ in 0..<20_000_000 { try machine.step() }
                    let frame = machine.bus.video.frame()
                    #expect(frame.width == 1024 && frame.height == 768 && machine.bus.video.displayEnabled)
                    #expect(Set(frame.pixels).count > 2)
                    print("\(depth)-bit redraw: \(Set(frame.pixels).count) colors, maximum depth \(maximumDepth)")
                }
                if depth == 16 {
                    // Finder redraws in x555 thousands of colors. A guest/DAFB base mismatch
                    // shows undrawn VRAM where the desktop pattern belongs (row 100, x 512-639).
                    for _ in 0..<20_000_000 { try machine.step() }
                    let frame = machine.bus.video.frame()
                    #expect(frame.width == 1024 && frame.height == 768 && machine.bus.video.bitsPerPixel == 16)
                    #expect(Set(frame.pixels[(700 * 1024)...]).count > 1)
                    #expect(Set(frame.pixels[(100 * 1024 + 512)..<(100 * 1024 + 640)]) == [0x606060, 0xA0A0A0])
                    if let output = ProcessInfo.processInfo.environment["MACCLASSIC_QUADRA_FRAME"] {
                        var data = Data("P6\n\(frame.width) \(frame.height)\n255\n".utf8)
                        for pixel in frame.pixels {
                            data.append(contentsOf: [UInt8(truncatingIfNeeded: pixel >> 16), UInt8(truncatingIfNeeded: pixel >> 8), UInt8(truncatingIfNeeded: pixel)])
                        }
                        try data.write(to: URL(fileURLWithPath: output + ".max\(maximumDepth).16.ppm"))
                    }
                }
                }
                // Let Finder redraw at the maximum depth; millions uses VRAM beyond 2 MB.
                for _ in 0..<20_000_000 { try machine.step() }
                let frame = machine.bus.video.frame()
                #expect(frame.width == 1024 && frame.height == 768 && machine.bus.video.bitsPerPixel == maximumDepth)
                #expect(Set(frame.pixels[(700 * 1024)...]).count > 1)
            }
            if let output = ProcessInfo.processInfo.environment["MACCLASSIC_QUADRA_FRAME"] {
                let frame = machine.bus.video.frame()
                var data = Data("P6\n\(frame.width) \(frame.height)\n255\n".utf8)
                for pixel in frame.pixels {
                    data.append(contentsOf: [UInt8(truncatingIfNeeded: pixel >> 16), UInt8(truncatingIfNeeded: pixel >> 8), UInt8(truncatingIfNeeded: pixel)])
                }
                try data.write(to: URL(fileURLWithPath: output + ".max\(maximumDepth).ppm"))
            }
            return
        }
    }
    Issue.record("ROM did not select 1024x768: \(machine.bus.video.width)x\(machine.bus.video.height)")
}

@Test func quadra700ExtendedVRAMOnlyForExperimentalMonitor() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    // Stock DAFB: 2 MB, so the third megabyte bus-errors.
    #expect(throws: Quadra700BusFault(faultAddress: 0xF920_0000, faultIsWrite: false)) { try bus.readByte(at: 0xF920_0000) }
    bus.video.monitor = .rgb1024x768
    try bus.writeLong(0xCAFE_F00D, at: 0xF93F_FFFC)
    #expect(try bus.readLong(at: 0xF93F_FFFC) == 0xCAFE_F00D)
    #expect(bus.video.vramCapacity == 4 * 1024 * 1024)
}

@Test func quadra700RejectsUnverifiedVideoROM() {
    #expect(throws: Quadra700BusError.unsupportedVideoROM) {
        try Quadra700(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize), monitor: .rgb1024x768)
    }
}

@Test func quadra700IODecodesVIAsMirrorsAndUnmappedSpace() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    // VIA1 DDRA at register 3 ($600), reachable through the $50F00000 mirror.
    try bus.writeByte(0x5A, at: 0x50F0_0600)
    #expect(try bus.readByte(at: 0x5000_0600) == 0x5A)
    #expect(bus.via1.directionA == 0x5A)
    // VIA2 is separate; word reads return the register on both lanes.
    try bus.writeWord(0x00A5, at: 0x5000_2600)
    #expect(bus.via2.directionA == 0xA5)
    #expect(try bus.readWord(at: 0x5004_2600) == 0xA5A5)
    // VIA2 port B input reports no NuBus error; VIA1 PA has diagnostic mode disabled.
    #expect(try bus.readByte(at: 0x5000_2000) == 0xCF)
    #expect(try bus.readByte(at: 0x5000_1E00) & 0x81 == 0x81) // PA6 is driven low by DDRA $5A
    // Beyond $50FFFFFF the I/O space is unmapped: reads 0, writes ignored.
    #expect(try bus.readByte(at: 0x5100_1C00) == 0)
    try bus.writeByte(0xFF, at: 0x5100_1C00)
    #expect(bus.via1.interruptEnable == 0)
    // Ethernet PROM: XOR of bytes 0–5 and byte 7 is $FF.
    var check: UInt8 = 0
    for index: UInt32 in [0, 1, 2, 3, 4, 5, 7] { check ^= try bus.readByte(at: 0x5000_8000 + index) }
    #expect(check == 0xFF)
    // Unimplemented devices report themselves.
    // SONIC silicon revision 6 in the low word of register $28; empty NuBus slot space bus-errors.
    #expect(try bus.readByte(at: 0x5000_A0A3) == 6)
    #expect(throws: Quadra700BusFault(faultAddress: 0xFEFF_FFFF, faultIsWrite: false)) { try bus.readByte(at: 0xFEFF_FFFF) }
}

@Test func quadra700EASCIdentifiesItselfAndClocksEmptyFIFOs() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    #expect(try bus.readByte(at: 0x50F1_4800) == 0xB0)
    #expect(try bus.readByte(at: 0x5001_4807) == 3)
    try bus.writeByte(1, at: 0x5001_4801)
    #expect(try bus.readByte(at: 0x5001_4801) == 1)
    for _ in 0..<69 { bus.tickVIAs() }
    #expect(try bus.readByte(at: 0x5001_4804) & 0x0F == 0x0F)
    #expect(try bus.readByte(at: 0x5001_5000) == 0xFF)
}

@Test func quadra700RAMBanksDecodeSixtyFourMiBWindows() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    _ = try bus.readByte(at: 0x4000_0000) // release the overlay
    try bus.writeByte(0x55, at: 0x0000_1000)
    #expect(try bus.readByte(at: 0x0040_1000) == 0x55) // bank A repeats every 4 MiB
    try bus.writeByte(0x66, at: 0x0400_2000)
    #expect(try bus.readByte(at: 0x0600_2000) == 0x66) // bank B repeats every 32 MiB
    #expect(try bus.readByte(at: 0x0000_2000) == 0)
    try bus.writeByte(0x77, at: 0x0800_0000)
    #expect(try bus.readByte(at: 0x0800_0000) == 0) // no third bank
}

@Test func quadra700MCUSwitchesBanksToContiguousDecode() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    _ = try bus.readByte(at: 0x4000_0000)
    try bus.writeByte(0x99, at: 0x0400_0000) // bank B base in windowed mode
    try bus.writeLong(1, at: 0x5000_E000)     // MCU register 0 bit 0
    #expect(bus.mcu.contiguous)
    #expect(try bus.readByte(at: UInt32(Quadra700Bus.bankASize)) == 0x99)
    #expect(try bus.readByte(at: 0x5000_E003) == 1)
    try bus.writeByte(0x11, at: UInt32(Quadra700Bus.ramSize - 1))
    #expect(try bus.readByte(at: UInt32(Quadra700Bus.ramSize - 1)) == 0x11)
    #expect(try bus.readByte(at: UInt32(Quadra700Bus.ramSize)) == 0)
}

@Test func quadra700SCCRegistersReachChannelsOnTheUpperLane() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    try bus.writeByte(0x02, at: 0x50F0_C000) // channel B control: select WR2
    try bus.writeByte(0x5A, at: 0x50F0_C000) // interrupt vector
    #expect(bus.scc.vector == 0x5A)
    #expect(try bus.readByte(at: 0x5000_C001) == 0)
}


@Test func quadra700SCSIReadsSectorThroughSelectionAndDMA() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    var image = [UInt8](repeating: 0, count: 4096)
    image[512] = 0x4C; image[513] = 0x4B
    bus.scsi.attach(try SCSIDisk(image: image), id: 0)
    let base: UInt32 = 0x50F0_F000
    // Non-DMA select with ATN: identify + READ(6) LBA 1, 1 block.
    for byte: UInt8 in [0x80, 0x08, 0, 0, 1, 1, 0] { try bus.writeByte(byte, at: base + 0x20) }
    try bus.writeByte(0x42, at: base + 0x30)
    #expect(try bus.readByte(at: base + 0x40) & 0x87 == 0x81) // IRQ, data in
    #expect(try bus.readByte(at: base + 0x50) == 0x18)
    #expect(try bus.readByte(at: base + 0x60) == 0) // sequence cleared by the interrupt read
    // DMA transfer of 512 bytes.
    try bus.writeByte(0x00, at: base + 0x00)
    try bus.writeByte(0x02, at: base + 0x10)
    try bus.writeByte(0x90, at: base + 0x30)
    #expect(try bus.readByte(at: 0x50F0_F100) == 0x4C)
    #expect(try bus.readByte(at: 0x50F0_F100) == 0x4B)
    for _ in 2..<512 { _ = try bus.readByte(at: 0x50F0_F100) }
    #expect(try bus.readByte(at: base + 0x40) & 0x97 == 0x93) // IRQ, TC0, status phase
    _ = try bus.readByte(at: base + 0x50)
    try bus.writeByte(0x11, at: base + 0x30) // initiator command complete
    #expect(try bus.readByte(at: base + 0x20) == 0) // GOOD
    #expect(try bus.readByte(at: base + 0x20) == 0) // COMMAND COMPLETE
    _ = try bus.readByte(at: base + 0x50)
    try bus.writeByte(0x12, at: base + 0x30)
    #expect(try bus.readByte(at: base + 0x50) == 0x20) // disconnect
}


@Test func quadra700DAFBRegistersPaletteAndTwoMegabyteVRAM() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    #expect(DAFB.vramSize == 2 * 1024 * 1024)
    try bus.writeLong(0x1234_5678, at: 0xF91F_FFFC)
    #expect(try bus.readLong(at: 0xF91F_FFFC) == 0x1234_5678)
    try bus.writeLong(0x80, at: 0xF980_0008) // stride 512 bytes
    #expect(try bus.readLong(at: 0xF980_0008) == 0x80 && bus.video.stride == 512)
    #expect(try bus.readLong(at: 0xF980_002C) >> 9 == 1) // DAFB version 1
    #expect(try bus.readLong(at: 0xF980_001C) == 1)    // Hi-Res monitor sense 6, inverted
    try bus.writeLong(5, at: 0xF980_0200)                // palette address 5
    for c: UInt32 in [0x11, 0x22, 0x33] { try bus.writeLong(c, at: 0xF980_0210) }
    #expect(bus.video.palette[5] == 0x112233)
    try bus.writeLong(0x1C, at: 0xF980_0220)             // 24-bit
    #expect(bus.video.bitsPerPixel == 32)
    try bus.writeLong(5, at: 0xF980_0104)                // VBL + cursor interrupt enable
    bus.frameTick()
    #expect(bus.video.interruptRequested && bus.via2.inputA & 0x40 == 0)
    #expect(try bus.readLong(at: 0xF980_0108) == 5)
    _ = try bus.readLong(at: 0xF980_0114)                // clear VBL
    _ = try bus.readLong(at: 0xF980_010C)                // clear cursor
    #expect(!bus.video.interruptRequested)
}

@Test func quadra700RTCSecondsAdvanceAndPulseCA2() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    let port: UInt32 = 0x5000_0000, direction: UInt32 = 0x5000_0400
    func seconds(_ bus: inout Quadra700Bus) throws -> UInt32 {
        var result: UInt32 = 0
        for index in 0..<4 {
            try bus.writeByte(7, at: port)
            try bus.writeByte(7, at: direction)
            try bus.writeByte(3, at: port)
            let command = UInt8(0x81 | index << 2)
            for bit in (0..<8).reversed() {
                let data = (command >> bit) & 1
                try bus.writeByte(2 | data, at: port)
                try bus.writeByte(data, at: port)
            }
            try bus.writeByte(6, at: direction)
            var byte: UInt32 = 0
            for _ in 0..<8 {
                try bus.writeByte(2, at: port)
                try bus.writeByte(0, at: port)
                byte = byte << 1 | UInt32(try bus.readByte(at: port) & 1)
            }
            try bus.writeByte(7, at: port)
            result |= byte << (index * 8)
        }
        return result
    }
    let start = try seconds(&bus)
    #expect(start > 3_800_000_000) // Seeded from the host clock, not left at 1904.
    for _ in 0..<29 { bus.frameTick() }
    #expect(try seconds(&bus) == start)
    #expect(bus.via1.interruptFlags & VIA6522.Interrupt.ca2 == 0)
    bus.frameTick()
    #expect(try seconds(&bus) == start + 1)
    #expect(bus.via1.interruptFlags & VIA6522.Interrupt.ca2 != 0)
    try bus.writeByte(VIA6522.Interrupt.ca2, at: 0x5000_1A00)
    #expect(bus.via1.interruptFlags & VIA6522.Interrupt.ca2 == 0)
    for _ in 0..<60 { bus.frameTick() }
    #expect(try seconds(&bus) == start + 2)
    #expect(bus.via1.interruptFlags & VIA6522.Interrupt.ca2 != 0)
}

@Test func quadra700StartsWith32BitAddressingPRAM() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    #expect((0x0C..<0x10).map { bus.rtc[pram: $0] } == Array("NuMc".utf8))
    #expect((0x76..<0x7C).map { bus.rtc[pram: $0] } == [0x00, 0x01, 0xFF, 0xFF, 0xFF, 0xDF])
    #expect(bus.rtc[pram: 0x8A] == 0x05)
    #expect((0..<256).filter { bus.rtc[pram: $0] != 0 }.count == 10)
    // The guest's own setting lasts for the session: device reset keeps PRAM.
    bus.rtc[pram: 0x8A] = 0
    bus.resetDevices()
    #expect(bus.rtc[pram: 0x8A] == 0)
}
