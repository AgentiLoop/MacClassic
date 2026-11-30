import Foundation
import Testing
@testable import MacClassicCore
@testable import M68K

/// Runs until the guest is about to execute _GetNextEvent or _WaitNextEvent, a clean
/// application-level point at which a test may temporarily borrow the CPU.
func runToGuestEventCall(_ machine: inout Quadra700) throws {
    for _ in 0..<50_000_000 {
        let cpu = machine.cpu
        let opcode = try withUnsafeMutablePointer(to: &machine.bus) { base in
            var memory = MC68040TranslatingBus(base: base, cpu: cpu, supervisor: true)
            return try memory.readWord(at: cpu.programCounter)
        }
        if !cpu.isStopped && (opcode == 0xA860 || opcode == 0xA970) { return }
        try machine.step()
    }
    Issue.record("Guest did not reach an event call")
}

@Test func eascStereoPCMAndFractionalClock() {
    var chip = EASC()
    chip.write(1, to: 0x801)
    chip.write(0, to: 0)
    chip.write(255, to: 0x400)
    chip.advance(instructions: 444) // 19,584,000 / 44,100 = 444.08 instructions a frame.
    #expect(chip.drainAudio().isEmpty)
    chip.advance(instructions: 1)
    #expect(chip.drainAudio() == [-1, Float(127) / 128])
    #expect(chip.drainAudio().isEmpty)
    chip.reset()
    chip.advance(instructions: Int(Quadra700.instructionsPerFrame))
    #expect(chip.drainAudio() == [Float](repeating: 0, count: 1470))
}

@Test func eascRateConversionAndCompressedSamples() {
    var chip = EASC()
    chip.write(1, to: 0x801)
    chip.write(0x7F, to: 0xF04)
    chip.write(0xFF, to: 0xF05)
    chip.write(0x80, to: 0xF08)
    chip.write(0, to: 0)
    chip.write(255, to: 0)
    chip.advance(instructions: 1777) // Four 44.1 kHz frames, two source samples.
    let pcm = chip.drainAudio()
    #expect(stride(from: 0, to: pcm.count, by: 2).map { pcm[$0] } == [0, -1, -1, Float(127) / 128])
    for (mode, packed, expected): (UInt8, UInt8, [Float]) in [
        (1, 0x40, [0.5]), (2, 0xC4, [0.5, -0.5]), (3, 0x39, [0.5, -1, -0.5, 0])
    ] {
        chip.reset()
        chip.write(1, to: 0x801)
        chip.write(mode, to: 0xF08)
        chip.write(0, to: 0) // No filter, no shift.
        chip.write(packed, to: 0)
        chip.advance(instructions: (expected.count * Quadra700.instructionsPerSecond + 44_099) / 44_100)
        let decoded = chip.drainAudio()
        #expect(stride(from: 0, to: decoded.count, by: 2).map { decoded[$0] } == expected)
    }
}

@Test func eascFIFOInterruptThresholdAcknowledgeAndReset() {
    var chip = EASC()
    chip.write(1, to: 0x801)
    for _ in 0..<513 {
        chip.write(128, to: 0)
        chip.write(128, to: 0x400)
    }
    chip.write(0, to: 0xF09)
    chip.advance(instructions: 889) // Two frames: pre-consumption levels 513, 512.
    #expect(!chip.interruptRequested)
    chip.advance(instructions: 444) // Pre-consumption level 511.
    #expect(chip.interruptRequested)
    #expect(chip.read(0x804) & 5 == 5)
    #expect(chip.interruptRequested) // B half-empty prevents acknowledgement.
    chip.write(1, to: 0xF09)
    #expect(!chip.interruptRequested)
    chip.write(0, to: 0xF09)
    #expect(chip.interruptRequested)
    for _ in 0..<3 { chip.write(128, to: 0x400) }
    #expect(chip.read(0x804) & 4 == 0)
    #expect(!chip.interruptRequested)
    chip.write(0x80, to: 0x803)
    #expect(chip.read(0x804) & 0xA == 0xA)
    chip.advance(instructions: 5_000_000)
    #expect(chip.drainAudio().count == 16_384)
    chip.reset()
    #expect(chip == EASC())
}

@Test func quadraSoundIRQReachesVIA2WithoutHostAudio() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    try bus.writeByte(0x90, at: 0x5000_3C00) // VIA2 CB1 interrupt enable.
    try bus.writeByte(1, at: 0x5001_4801)
    try bus.writeByte(0, at: 0x5001_4F09)
    #expect(!bus.via2.interruptRequested)
    for _ in 0..<69 { bus.tickVIAs() }
    #expect(bus.easc.interruptRequested)
    #expect(bus.via2.interruptRequested)
    #expect(try bus.readByte(at: 0x5000_3A00) & 0x90 == 0x90)
    try bus.writeByte(1, at: 0x5001_4F09)
    try bus.writeByte(0x10, at: 0x5000_3A00)
    #expect(!bus.via2.interruptRequested)
    try bus.writeByte(0, at: 0x5001_4F09)
    #expect(bus.via2.interruptRequested)
}

@Test func quadraGuestSystemBeepCompletesWithAudio() throws {
    let env = ProcessInfo.processInfo.environment
    guard let rom = env["MACCLASSIC_QUADRA_ROM"], let disk = env["MACCLASSIC_QUADRA_DISK"] else { return }
    var machine = try Quadra700(rom: Array(Data(contentsOf: URL(fileURLWithPath: rom))))
    machine.bus.scsi.attach(try SCSIDisk(image: Array(Data(contentsOf: URL(fileURLWithPath: disk)))), id: 0)
    var startup: [Float] = []
    var heldDC = false
    for instruction in 0..<250_000_000 {
        try machine.step()
        if instruction % 200_000 == 0 {
            var digital = machine.bus.easc
            let raw = digital.drainAudio()
            let pcm = machine.bus.easc.drainSpeakerAudio()
            startup.append(contentsOf: pcm)
            if instruction >= 36_000_000 && instruction <= 120_000_000 {
                heldDC = heldDC || raw.contains { abs($0) > 0.9 }
                #expect(pcm.allSatisfy { abs($0) < 0.0001 })
            }
        }
        if instruction == 140_000_000 { machine.bus.adb.key(0x24, down: true) }
        if instruction == 141_000_000 { machine.bus.adb.key(0x24, down: false) }
    }
    #expect(heldDC)
    #expect(startup.contains { abs($0) > 0.1 })
    #expect(startup.suffix(44_100).allSatisfy { abs($0) < 0.0001 })
    try runToGuestEventCall(&machine)
    _ = machine.bus.easc.drainSpeakerAudio()
    let before = machine.cpu
    let stack = before[address: 7], code = stack - 64
    try withUnsafeMutablePointer(to: &machine.bus) { base in
        var memory = MC68040TranslatingBus(base: base, cpu: before, supervisor: true)
        try memory.writeWord(10, at: stack - 2)
        try memory.writeWord(0xA9C8, at: code) // SysBeep(duration), Pascal stack argument.
    }
    machine.cpu[address: 7] = stack - 2
    machine.cpu.programCounter = code
    var returned = false
    var audio: [Float] = []
    for instruction in 0..<24_000_000 {
        try machine.step()
        if !returned && machine.cpu.programCounter == code + 2 {
            returned = true
            machine.cpu = before
        }
        if instruction % 200_000 == 0 { audio.append(contentsOf: machine.bus.easc.drainSpeakerAudio()) }
    }
    #expect(returned)
    #expect(audio.suffix(44_100).allSatisfy { abs($0) < 0.0001 })
    if let output = env["MACCLASSIC_AUDIO_CAPTURE"] {
        try startup.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: output + ".startup.f32")) }
        try audio.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: output + ".beep.f32")) }
    }
    if let output = env["MACCLASSIC_QUADRA_FRAME"] {
        // Exercise Finder keyboard navigation through the emulated ADB keyboard.
        func key(_ code: UInt8, command: Bool = false) throws {
            if command { machine.bus.adb.key(0x37, down: true) }
            machine.bus.adb.key(code, down: true)
            for _ in 0..<200_000 { try machine.step() }
            machine.bus.adb.key(code, down: false)
            if command { machine.bus.adb.key(0x37, down: false) }
            for _ in 0..<400_000 { try machine.step() }
        }
        // Untitled disk, System Folder, Control Panels, Sound.
        for name: [UInt8] in [[0x20], [0x01], [0x08], [0x01, 0x1F, 0x20, 0x2D, 0x02]] {
            for code in name { try key(code) }
            try key(0x1F, command: true)
            for _ in 0..<12_000_000 { try machine.step() }
        }
        let frame = machine.bus.video.frame()
        var data = Data("P6\n\(frame.width) \(frame.height)\n255\n".utf8)
        for pixel in frame.pixels {
            data.append(contentsOf: [UInt8(truncatingIfNeeded: pixel >> 16), UInt8(truncatingIfNeeded: pixel >> 8), UInt8(truncatingIfNeeded: pixel)])
        }
        try data.write(to: URL(fileURLWithPath: output))
        try key(0x0D, command: true) // Close Sound; a hung panel cannot process this.
        for _ in 0..<4_000_000 { try machine.step() }
        let closed = machine.bus.video.frame()
        #expect(closed.pixels != frame.pixels)
        var closedData = Data("P6\n\(closed.width) \(closed.height)\n255\n".utf8)
        for pixel in closed.pixels {
            closedData.append(contentsOf: [UInt8(truncatingIfNeeded: pixel >> 16), UInt8(truncatingIfNeeded: pixel >> 8), UInt8(truncatingIfNeeded: pixel)])
        }
        try closedData.write(to: URL(fileURLWithPath: output + ".closed.ppm"))
    }
    #expect(audio.contains { $0 > 0.01 })
    #expect(audio.contains { $0 < -0.01 })
    print("Guest SysBeep returned: \(returned), audio frames: \(audio.count / 2), range: \(audio.min() ?? 0)...\(audio.max() ?? 0)")
}

@Test func eascSpeakerRemovesHeldDCWithoutChangingDigitalState() {
    var speaker = EASC()
    speaker.write(1, to: 0x801)
    speaker.write(0, to: 0)
    speaker.write(128, to: 0x400)
    speaker.advance(instructions: 445)
    speaker.write(0, to: 0x801) // Disabled DAC retains the last stereo sample.
    var digital = speaker
    for _ in 0..<10 {
        speaker.advance(instructions: Int(Quadra700.instructionsPerFrame))
        digital.advance(instructions: Int(Quadra700.instructionsPerFrame))
        let filtered = speaker.drainSpeakerAudio()
        let raw = digital.drainAudio()
        #expect(stride(from: 0, to: raw.count, by: 2).allSatisfy { raw[$0] == -1 })
        #expect(stride(from: 1, to: filtered.count, by: 2).allSatisfy { filtered[$0] == 0 })
        #expect(speaker.registers == digital.registers)
        #expect(speaker.interruptRequested == digital.interruptRequested)
    }
    speaker.advance(instructions: Int(Quadra700.instructionsPerFrame))
    #expect(speaker.drainSpeakerAudio().allSatisfy { abs($0) < 0.0001 })
    speaker.reset()
    #expect(speaker == EASC())
}

@Test func eascSpeakerPreservesToneAndChunkContinuity() {
    var chip = EASC()
    chip.write(1, to: 0x801)
    for frame in 0..<1024 {
        chip.write(UInt8(128 + Int(64 * sin(Double(frame) * 2 * .pi / 44.1))), to: 0)
        chip.write(128, to: 0x400)
    }
    var chunked = chip
    chip.advance(instructions: 390_000)
    let whole = chip.drainSpeakerAudio()
    var pieces: [Float] = []
    for _ in 0..<12 {
        chunked.advance(instructions: 32_500)
        pieces.append(contentsOf: chunked.drainSpeakerAudio())
        #expect(chunked.drainSpeakerAudio().isEmpty)
    }
    #expect(pieces == whole)
    let left = stride(from: 200, to: whole.count, by: 2).map { whole[$0] }
    let rms = sqrt(left.reduce(Float(0)) { $0 + $1 * $1 } / Float(left.count))
    #expect(rms > 0.33 && rms < 0.37)
    #expect(stride(from: 1, to: whole.count, by: 2).allSatisfy { whole[$0] == 0 })
}
