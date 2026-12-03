import Foundation
import Testing
@testable import MacClassicCore
@testable import M68K

private struct SerialError: Error, CustomStringConvertible {
    let description: String
}

/// What the guest's Serial Driver reported for one Open, Write, Close of the modem port.
private struct SerialSession {
    var open: Int16, write: Int16, close: Int16
    var reference: Int16
    var written: UInt32
    /// Guest time from the Write call to its return.
    var seconds: Double
    /// One character on the wire, from the SCC's registers during the Write.
    var characterSeconds: Double
}

private let serialBytes = Array("Sixteen bytes.\r\n".utf8)

/// Seconds for one asynchronous character as channel A is programmed, or nil while its
/// transmitter is off. The SCC is clocked at 3.672 MHz.
private func characterSeconds(_ scc: SCC8530) -> Double? {
    let mode = scc.configuration(4, channel: .a), transmit = scc.configuration(5, channel: .a)
    guard transmit & 8 != 0, mode & 0x0C != 0 else { return nil }
    let constant = Double(Int(scc.configuration(12, channel: .a)) | Int(scc.configuration(13, channel: .a)) << 8)
    let divisor = [1.0, 16, 32, 64][Int(mode >> 6)]
    let data = [5.0, 7, 6, 8][Int(transmit >> 5 & 3)]
    let stop = [0, 1, 1.5, 2][Int(mode >> 2 & 3)]
    return (1 + data + (mode & 1 != 0 ? 1 : 0) + stop) * divisor * 2 * (constant + 2) / 3_672_000
}

/// The parameter block for all three calls: ioNamePtr, ioBuffer and ioReqCount.
private func parameterBlock(name: UInt32, buffer: UInt32) -> [UInt8] {
    var block = [UInt8](repeating: 0, count: 80)
    func long(_ value: UInt32, at offset: Int) {
        for index in 0..<4 { block[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * UInt32(index))) }
    }
    long(name, at: 18)
    long(buffer, at: 32)
    long(UInt32(serialBytes.count), at: 36)
    return block
}

/// Opens ".AOut", writes sixteen bytes and closes it, on the Classic. The 68000 code that
/// does so lies in the bottom rows of the screen, which nothing else uses, and the event
/// call the Finder was about to make jumps to it once.
private func classicSerialSession(_ machine: inout MacintoshClassic) throws -> SerialSession {
    var origin: UInt32 = 0
    for _ in 0..<50_000_000 {
        let pc = machine.cpu.programCounter
        if !machine.cpu.isStopped, pc < 0x40_0000, pc & 1 == 0 {
            let opcode = try machine.bus.readWord(at: pc)
            if opcode == 0xA860 || opcode == 0xA970 { origin = pc; break }
        }
        try machine.step()
    }
    guard origin != 0 else { throw SerialError(description: "the Classic did not reach an event call") }
    let base = (try machine.bus.readLong(at: 0x824) & 0x00FF_FFFF) + 64 * 336
    let results = base + 64, name = base + 72, buffer = base + 80, block = base + 96
    var code: [UInt16] = [0x48E7, 0xFFFE]                 // MOVEM.L D0-D7/A0-A6,-(A7)
    func lea(_ target: UInt32, register: UInt16) {        // LEA target(PC),An
        code += [0x41FA | register << 9, UInt16(truncatingIfNeeded: Int(target) - Int(base) - code.count * 2 - 2)]
    }
    for (trap, offset): (UInt16, UInt16) in [(0xA000, 0), (0xA003, 2), (0xA001, 4)] {
        lea(block, register: 0)
        code.append(trap)                                 // _Open, _Write, _Close
        lea(results, register: 1)
        code += offset == 0 ? [0x3280] : [0x3340, offset] // MOVE.W D0,offset(A1)
    }
    code += [0x337C, 0x4F4B, 0x0006]                      // MOVE.W #'OK',6(A1)
    code += [0x4CDF, 0x7FFF]                              // MOVEM.L (A7)+,D0-D7/A0-A6
    code += [0x4EF9, UInt16(origin >> 16), UInt16(truncatingIfNeeded: origin)]
    var bytes = code.flatMap { [UInt8($0 >> 8), UInt8(truncatingIfNeeded: $0)] }
    precondition(bytes.count <= 64)
    bytes += [UInt8](repeating: 0, count: 64 - bytes.count)
    bytes += [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0]
    bytes += [5] + Array(".AOut".utf8) + [0, 0]
    bytes += serialBytes
    bytes += parameterBlock(name: name, buffer: buffer)
    let jump: [UInt8] = [0x4E, 0xF9, 0, UInt8(truncatingIfNeeded: base >> 16), UInt8(truncatingIfNeeded: base >> 8), UInt8(truncatingIfNeeded: base)]
    var screen: [UInt8] = [], replaced: [UInt8] = []
    for offset in 0..<bytes.count {
        screen.append(try machine.bus.readByte(at: base + UInt32(offset)))
        try machine.bus.writeByte(bytes[offset], at: base + UInt32(offset))
    }
    for offset in 0..<jump.count {
        replaced.append(try machine.bus.readByte(at: origin + UInt32(offset)))
        try machine.bus.writeByte(jump[offset], at: origin + UInt32(offset))
    }
    var session = SerialSession(open: -1, write: -1, close: -1, reference: 0, written: 0, seconds: 0, characterSeconds: 0)
    var writeStart: UInt64?, done = false
    for _ in 0..<60_000_000 {
        try machine.step()
        let pc = machine.cpu.programCounter
        if !replaced.isEmpty, pc >= base, pc < base + 64 {
            for offset in 0..<replaced.count { try machine.bus.writeByte(replaced[offset], at: origin + UInt32(offset)) }
            replaced = []
        }
        if pc == base + 20, writeStart == nil { writeStart = machine.elapsedClocks }
        if let start = writeStart, session.seconds == 0 {
            if let character = characterSeconds(machine.bus.scc) { session.characterSeconds = character }
            if pc == base + 22 { session.seconds = Double(machine.elapsedClocks - start) / 7_833_600 }
        }
        if try machine.bus.readWord(at: results + 6) == 0x4F4B, pc == origin { done = true; break }
    }
    guard done else {
        throw SerialError(description: "the Classic's Serial Driver calls did not return: PC \(String(machine.cpu.programCounter, radix: 16)), results \(String(try machine.bus.readLong(at: results), radix: 16))")
    }
    session.open = Int16(bitPattern: try machine.bus.readWord(at: results))
    session.write = Int16(bitPattern: try machine.bus.readWord(at: results + 2))
    session.close = Int16(bitPattern: try machine.bus.readWord(at: results + 4))
    session.reference = Int16(bitPattern: try machine.bus.readWord(at: block + 24))
    session.written = try machine.bus.readLong(at: block + 40)
    for offset in 0..<screen.count { try machine.bus.writeByte(screen[offset], at: base + UInt32(offset)) }
    return session
}

/// The same three calls on the Quadra, made for the guest at one of its event calls.
private func quadraSerialSession(_ machine: inout Quadra700) throws -> SerialSession {
    try runToGuestEventCall(&machine)
    let before = machine.cpu
    let base = (machine.cpu[address: 7] - 512) & ~3
    let name = base + 80, buffer = base + 96, code = base + 128
    var bytes = parameterBlock(name: name, buffer: buffer)
    bytes += [5] + Array(".AOut".utf8) + [UInt8](repeating: 0, count: 10)
    bytes += serialBytes + [UInt8](repeating: 0, count: 16)
    bytes += [0xA0, 0x00, 0xA0, 0x03, 0xA0, 0x01, 0x60, 0xFE]   // _Open, _Write, _Close, BRA.S *
    try withUnsafeMutablePointer(to: &machine.bus) { pointer in
        var memory = MC68040TranslatingBus(base: pointer, cpu: before, supervisor: true)
        for (offset, byte) in bytes.enumerated() { try memory.writeByte(byte, at: base + UInt32(offset)) }
    }
    machine.cpu[address: 7] = base - 64
    machine.cpu.programCounter = code
    var session = SerialSession(open: -1, write: -1, close: -1, reference: 0, written: 0, seconds: 0, characterSeconds: 0)
    var results: [Int16] = []
    for call in 0..<3 {
        machine.cpu[address: 0] = base
        let start = machine.executedInstructions
        var returned = false
        for _ in 0..<60_000_000 {
            try machine.step()
            if call == 1, let character = characterSeconds(machine.bus.scc) { session.characterSeconds = character }
            if machine.cpu.programCounter == code + UInt32(2 * call + 2) { returned = true; break }
        }
        guard returned else {
            throw SerialError(description: "the Quadra's Serial Driver call \(call) did not return: PC \(String(machine.cpu.programCounter, radix: 16)), results \(results)")
        }
        if call == 1 { session.seconds = Double(machine.executedInstructions - start) / Double(Quadra700.instructionsPerSecond) }
        results.append(Int16(truncatingIfNeeded: machine.cpu[data: 0]))
    }
    session.open = results[0]
    session.write = results[1]
    session.close = results[2]
    let cpu = machine.cpu
    try withUnsafeMutablePointer(to: &machine.bus) { pointer in
        var memory = MC68040TranslatingBus(base: pointer, cpu: cpu, supervisor: true)
        session.reference = Int16(bitPattern: try memory.readWord(at: base + 24))
        session.written = try memory.readLong(at: base + 40)
    }
    machine.cpu = before
    return session
}

/// With nothing plugged into the modem port, a Mac still sends: the Serial Driver hands
/// the SCC one byte at each transmit interrupt and the write returns when it has handed
/// over the last, a character time apiece.
private func expectSent(_ session: SerialSession) {
    #expect(session.open == 0)
    #expect(session.reference == -7)
    #expect(session.write == 0)
    #expect(session.written == UInt32(serialBytes.count))
    #expect(session.close == 0)
    #expect(session.characterSeconds > 0.0005 && session.characterSeconds < 0.002, "\(session.characterSeconds)")
    let characters = session.seconds / session.characterSeconds
    #expect(characters > Double(serialBytes.count - 3) && characters < Double(serialBytes.count + 3), "\(characters) character times")
}

/// Opt-in: MACCLASSIC_TEST_ROM and MACCLASSIC_CLASSIC_DISK, a System 7 image for the
/// Classic; only a temporary copy is written.
@Test func classicSerialDriverSendsWithNothingConnected() throws {
    let env = ProcessInfo.processInfo.environment
    guard let romPath = env["MACCLASSIC_TEST_ROM"], let diskPath = env["MACCLASSIC_CLASSIC_DISK"] else { return }
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.copyItem(at: URL(fileURLWithPath: diskPath), to: temporary)
    defer { try? FileManager.default.removeItem(at: temporary) }
    var machine = try MacintoshClassic(rom: Array(Data(contentsOf: URL(fileURLWithPath: romPath))))
    try machine.bus.scsi.attachWritableDisk(at: temporary)
    defer { try? machine.bus.scsi.disk?.eject(force: true) }
    for instruction in 0..<160_000_000 {
        try machine.step()
        if instruction % 20_000_000 == 10_000_000 { machine.bus.adb.key(0x24, down: true) }
        if instruction % 20_000_000 == 11_000_000 { machine.bus.adb.key(0x24, down: false) }
    }
    machine.bus.adb.releaseInput()
    let session = try classicSerialSession(&machine)
    print("Classic serial session: \(session)")
    expectSent(session)
    // The Finder carries on.
    for _ in 0..<20_000_000 { try machine.step() }
    #expect(!machine.cpu.isStopped)
}

/// Opt-in: MACCLASSIC_QUADRA_ROM and MACCLASSIC_QUADRA_DISK, a System 7.5 image that is
/// only read.
@Test func quadraSerialDriverSendsWithNothingConnected() throws {
    let env = ProcessInfo.processInfo.environment
    guard let romPath = env["MACCLASSIC_QUADRA_ROM"], let diskPath = env["MACCLASSIC_QUADRA_DISK"] else { return }
    var machine = try Quadra700(rom: Array(Data(contentsOf: URL(fileURLWithPath: romPath))))
    machine.bus.scsi.attach(try SCSIDisk(image: Array(Data(contentsOf: URL(fileURLWithPath: diskPath)))), id: 0)
    // Let the improper-shutdown alert draw before Return answers it.
    try machine.run(instructions: 250_000_000)
    machine.bus.adb.key(0x24, down: true)
    try machine.run(instructions: 1_000_000)
    machine.bus.adb.key(0x24, down: false)
    try machine.run(instructions: 49_000_000)
    let session = try quadraSerialSession(&machine)
    print("Quadra serial session: \(session)")
    expectSent(session)
    try machine.run(instructions: 20_000_000)
    try runToGuestEventCall(&machine)
}
