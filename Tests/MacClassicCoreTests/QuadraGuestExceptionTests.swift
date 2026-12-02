import Testing
@testable import MacClassicCore
@testable import M68K

/// A guest that executes an unassigned opcode, a line F opcode that no coprocessor
/// answers, or an instruction at an odd address is the guest's crash: the exception
/// goes through the guest's vector, and Mac OS shows its system error alert.
@Test func quadraGuestCrashesTakeTheGuestsExceptionVectors() throws {
    var rom = [UInt8](repeating: 0, count: Quadra700Bus.romSize)
    rom.replaceSubrange(0..<8, with: [0, 0, 0x20, 0, 0x40, 0x80, 0, 0x10])
    let cases: [(name: String, vector: UInt32, opcode: UInt16, oddPC: Bool)] = [
        ("illegal instruction", 4, 0x4AFC, false),
        ("line F", 11, 0xFFFF, false),
        ("address error", 3, 0x4E71, true),
    ]
    for crash in cases {
        var machine = try Quadra700(rom: rom)
        let handler: UInt32 = 0x3000, code: UInt32 = 0x3100
        _ = try machine.bus.readByte(at: 0x4000_0000)        // the ROM's first access to its own address removes the overlay
        try machine.bus.writeLong(handler, at: crash.vector * 4)
        try machine.bus.writeWord(0x702A, at: handler)           // MOVEQ #42,D0
        try machine.bus.writeWord(0x60FE, at: handler + 2)       // BRA to itself
        try machine.bus.writeWord(crash.opcode, at: code)
        machine.cpu.statusRegister = 0x2700
        machine.cpu.programCounter = crash.oddPC ? code + 1 : code
        try machine.run(instructions: 3)
        #expect(machine.cpu[data: 0] == 42, "\(crash.name): the guest's handler executes")
        #expect(machine.cpu.programCounter == handler + 2, "\(crash.name): the guest's handler runs")
        #expect(machine.cpu.statusRegister & 0x2000 != 0, "\(crash.name): in supervisor state")
    }
}

@Test func classicGuestCrashesTakeTheGuestsExceptionVectors() throws {
    let cases: [(name: String, vector: UInt32, opcode: UInt16, oddPC: Bool)] = [
        ("illegal instruction", 4, 0x4AFC, false),
        ("line F", 11, 0xFFFF, false),
        ("address error", 3, 0x4E71, true),
    ]
    for crash in cases {
        let handler: UInt32 = 0x3000, code: UInt32 = 0x3100
        var rom = [UInt8](repeating: 0, count: MacintoshBus.romSize)
        rom.replaceSubrange(0..<8, with: [0, 0, 0x20, 0, 0, 0x40, 0, 0x10])
        // JMP from the reset entry to the crashing instruction in RAM.
        rom.replaceSubrange(0x10..<0x16, with: [0x4E, 0xF9, 0, 0, 0x31, crash.oddPC ? 1 : 0])
        var machine = try MacintoshClassic(rom: rom)
        try machine.bus.writeLong(handler, at: crash.vector * 4)
        try machine.bus.writeWord(0x702A, at: handler)           // MOVEQ #42,D0
        try machine.bus.writeWord(0x60FE, at: handler + 2)       // BRA to itself
        try machine.bus.writeWord(crash.opcode, at: code)
        for _ in 0..<4 { try machine.step() }
        #expect(machine.cpu[data: 0] == 42, "\(crash.name): the guest's handler executes")
        #expect(machine.cpu.programCounter == handler + 2, "\(crash.name): the guest's handler runs")
        #expect(machine.cpu.statusRegister & 0x2000 != 0, "\(crash.name): in supervisor state")
    }
}
