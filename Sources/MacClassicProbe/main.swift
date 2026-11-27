import Foundation
import MacClassicCore
import Darwin

func hex(_ value: UInt32) -> String { String(format: "%08X", value) }

func report(_ machine: MacintoshClassic) {
    print("PC=\(hex(machine.cpu.programCounter)) SSP=\(hex(machine.cpu.supervisorStackPointer)) SR=\(hex(UInt32(machine.cpu.statusRegister)))")
    print("instructions=\(machine.executedInstructions) clocks=\(machine.elapsedClocks) overlay=\(machine.bus.overlayEnabled) stopped=\(machine.cpu.isStopped)")
    for index in 0..<8 {
        print("D\(index)=\(hex(machine.cpu[data: index])) A\(index)=\(hex(machine.cpu[address: index]))")
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard (1...2).contains(arguments.count) else {
    print("Usage: MacClassicProbe <ROM path> [instruction limit, default 100000]")
    exit(2)
}
guard let limit = Int(arguments.count == 2 ? arguments[1] : "100000"), limit > 0 else {
    print("Instruction limit must be a positive integer.")
    exit(2)
}

do {
    let rom = Array(try Data(contentsOf: URL(fileURLWithPath: arguments[0])))
    var machine = try MacintoshClassic(rom: rom)
    print("Reset PC=\(hex(machine.cpu.programCounter)) SSP=\(hex(machine.cpu.supervisorStackPointer)) ROM=\(rom.count) bytes")
    var recentPCs: [UInt32] = []
    do {
        for _ in 0..<limit {
            recentPCs.append(machine.cpu.programCounter)
            if recentPCs.count > 16 { recentPCs.removeFirst() }
            if try machine.step() == 0 { break }
        }
        print(machine.cpu.isStopped ? "CPU stopped." : "Instruction limit reached; boot success is not implied.")
        report(machine)
    } catch {
        print("Execution halted: \(error)")
        print("Recent PCs: \(recentPCs.map(hex).joined(separator: " "))")
        report(machine)
        exit(1)
    }
} catch {
    print("Unable to load machine: \(error)")
    exit(2)
}
