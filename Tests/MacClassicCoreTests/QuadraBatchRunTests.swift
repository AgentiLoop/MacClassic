import Foundation
import Testing
@testable import MacClassicCore

/// `Quadra700.run` batches instructions between device ticks; `step` does not. Booting the
/// real ROM and system both ways must leave the two machines in the same state.
/// Opt-in: MACCLASSIC_QUADRA_ROM and MACCLASSIC_QUADRA_DISK, as for the system beep test.
@Test func quadraBatchedRunMatchesSingleSteps() throws {
    let env = ProcessInfo.processInfo.environment
    guard let rom = env["MACCLASSIC_QUADRA_ROM"], let disk = env["MACCLASSIC_QUADRA_DISK"] else { return }
    var stepped = try Quadra700(rom: Array(Data(contentsOf: URL(fileURLWithPath: rom))))
    stepped.bus.scsi.attach(try SCSIDisk(image: Array(Data(contentsOf: URL(fileURLWithPath: disk)))), id: 0)
    var batched = stepped
    let total = 260_000_000
    var done = 0
    // Odd slice lengths, so that slices end between device ticks; a key press on the way
    // dismisses the improper-shutdown warning some images show.
    for (index, slice) in [1, 24, 25, 26, 99_991, 7, 1_000_003].cycled(to: total).enumerated() {
        if done >= 200_000_000 && done < 201_500_000 {
            let down = index % 2 == 0
            stepped.bus.adb.key(0x24, down: down)
            batched.bus.adb.key(0x24, down: down)
        }
        for _ in 0..<slice { try stepped.step() }
        try batched.run(instructions: slice)
        done += slice
        if stepped.cpu != batched.cpu || stepped.executedInstructions != batched.executedInstructions {
            Issue.record("CPU state diverged within the \(slice) instructions before \(done)")
            return
        }
    }
    #expect(stepped.executedInstructions == UInt64(total))
    #expect(stepped.bus.ram == batched.bus.ram)
    #expect(stepped.bus.video == batched.bus.video)
    #expect(stepped.bus.scsi == batched.bus.scsi)
    #expect(stepped.bus.via1 == batched.bus.via1 && stepped.bus.via2 == batched.bus.via2)
    #expect(stepped.bus.easc == batched.bus.easc && stepped.bus.adb == batched.bus.adb)
    // The run got somewhere: the system has drawn a desktop and used the disk.
    #expect((stepped.bus.scsi.targets[0]?.commandCount ?? 0) > 100)
}

private extension Array where Element == Int {
    /// The elements repeated in order until they sum to `total`, the last one shortened.
    func cycled(to total: Int) -> [Int] {
        var result: [Int] = [], sum = 0, index = 0
        while sum < total {
            let next = Swift.min(self[index % count], total - sum)
            result.append(next)
            sum += next
            index += 1
        }
        return result
    }
}
