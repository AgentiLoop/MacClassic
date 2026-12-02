import Foundation
import Testing
import MacClassicCore
@testable import Classic

@MainActor
@Test func changingDiskAfterShutdownReopensRetainedDisks() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let urls = try (0..<3).map { index in
        let url = directory.appendingPathComponent("disk\(index).img")
        var bytes = Data(repeating: UInt8(index + 1), count: 4096)
        bytes[1024] = 0x42; bytes[1025] = 0x44
        bytes[1034] = 1; bytes[1035] = 0
        try bytes.write(to: url)
        return url
    }
    for model in MachineModel.allCases {
        for changedID in 0...1 {
            for remove in [false, true] {
                let engine: any MachineEngine
                if model == .classic {
                    var rom = [UInt8](repeating: 0, count: MacintoshBus.romSize)
                    rom.replaceSubrange(0..<8, with: [0, 0, 0x20, 0, 0, 0x40, 0, 0x10])
                    engine = MachineEmulator(machine: try MacintoshClassic(rom: rom), limit: 0, turbo: true)
                } else if model == .classicII {
                    var rom = [UInt8](repeating: 0, count: ClassicIIBus.romSize)
                    rom.replaceSubrange(0..<8, with: [0, 0, 0x20, 0, 0, 0xA0, 0, 0x10])
                    engine = MachineEmulator(machine: try MacintoshClassicII(rom: rom), limit: 0, turbo: true)
                } else {
                    var rom = [UInt8](repeating: 0, count: Quadra700Bus.romSize)
                    rom.replaceSubrange(0..<8, with: [0, 0, 0x20, 0, 0x40, 0x80, 0, 0x10])
                    engine = MachineEmulator(machine: try Quadra700(rom: rom), limit: 0, turbo: true)
                }
                defer { for disk in engine.media.hardDisks { try? disk.eject(force: true) } }
                for id in 0...1 {
                    let disk = try SCSIDisk(writableImageAt: urls[id])
                    engine.apply(.attachHardDisk(disk, id: id))
                    try disk.eject()
                }
                let replacement = try remove ? nil : SCSIDisk(writableImageAt: urls[2])
                let missing = directory.appendingPathComponent("missing.img")
                var media = MachineDisplay.Media(boot: urls[0], second: urls[1])
                // A failed reopen must stop the caller before replacement/reset.
                var unavailable = media
                if changedID == 0 { unavailable.second = missing } else { unavailable.boot = missing }
                #expect(throws: (any Error).self) {
                    try MachineDisplay.reopenClosedDisks(on: engine, media: unavailable, excluding: changedID)
                }
                #expect(engine.media.hardDisk(id: changedID)?.isEjected == true)
                #expect(engine.media.hardDisk(id: 1 - changedID)?.isEjected == true)
                // The old image being replaced is not needed, even if it disappeared.
                if changedID == 0 { media.boot = missing } else { media.second = missing }
                try MachineDisplay.reopenClosedDisks(on: engine, media: media, excluding: changedID)
                #expect(engine.media.hardDisk(id: changedID)?.isEjected == true)
                // Already-open disks must not be reopened (their exclusive locks are held).
                try MachineDisplay.reopenClosedDisks(on: engine, media: media, excluding: changedID)
                engine.apply(.changeHardDisk(replacement, id: changedID))
                var retained = try #require(engine.media.hardDisk(id: 1 - changedID))
                #expect(!retained.isEjected)
                let read = retained.execute([0x08, 0, 0, 0, 1, 0])
                #expect(read.status == 0)
                #expect(read.data == [UInt8](repeating: UInt8(2 - changedID), count: 512))
                #expect((engine.media.hardDisk(id: changedID) == nil) == remove)
                if var changed = engine.media.hardDisk(id: changedID) {
                    #expect(changed.execute([0x08, 0, 0, 0, 1, 0]).data == [UInt8](repeating: 3, count: 512))
                }
            }
        }
    }
}
