import Foundation
import Testing
import MacClassicCore
@testable import Classic

private struct RememberedMediaMachine: EmulatedMachine {
    static let displayName = "Remembered media test"
    static let unitsPerSecond = 1000.0
    static let unitsPerFrame: UInt64 = 100
    static let unitsPerSlice: UInt64 = 1
    static let audioSampleRate = 22050.0
    static let audioChannels = 1
    var parameterRAM = [UInt8](repeating: 0, count: 256)
    var elapsedUnits: UInt64 = 0
    var executedInstructions: UInt64 = 0
    var programCounter: UInt32 = 0
    var isPoweredDown: Bool { false }
    var registerLines: [String] { [] }
    var floppyDrives = [FloppyPort(), FloppyPort()]
    var hasFloppyDrive = true
    var cdromDrive: SCSICDROM? = SCSICDROM()
    var disks = [Int: SCSIDisk]()
    func hardDisk(id: Int) -> SCSIDisk? { disks[id] }
    mutating func attachHardDisk(_ disk: SCSIDisk, id: Int) { disks[id] = disk }
    mutating func detachHardDisk(id: Int) -> SCSIDisk? { disks.removeValue(forKey: id) }
    mutating func reset() throws {}
    mutating func advance(units: UInt64) throws {}
    mutating func drainAudio() -> [Float] { [] }
    func framebuffer() -> PackedFramebuffer {
        PackedFramebuffer(width: 8, height: 1, rowBytes: 1, bitsPerPixel: 1,
                          bytes: [0], palette: [UInt32](repeating: 0, count: 256))
    }
    mutating func key(_ code: UInt8, down: Bool) {}
    mutating func mouse(dx: Int, dy: Int, down: Bool) {}
    mutating func releaseInput() {}
    func saveScreen(to path: String) throws {}
}

@MainActor
@Test func modelSwitchRestoresEachRememberedDriveIndependently() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let suite = "MacClassic.RememberedMediaTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
    let keys = ["SecondDisk", "CDImage", "Floppy0", "Floppy1"]
    let valid = try keys.map { key in
        let url = directory.appendingPathComponent("\(key).img")
        try Data(repeating: 0, count: 4096).write(to: url)
        return url
    }
    let invalid = directory.appendingPathComponent("empty.img")
    try Data().write(to: invalid)

    for model in MachineModel.allCases {
        // Each individual failure, all failures together, and all drives healthy.
        for failed in [[0], [1], [2], [3], [0, 1, 2, 3], []] {
            for (index, key) in keys.enumerated() {
                defaults.set((failed.contains(index) ? invalid : valid[index]).path,
                             forKey: "\(key).\(model.rawValue)")
            }
            let engine = MachineEmulator(machine: RememberedMediaMachine(), limit: 0, turbo: true)
            defer { for disk in engine.media.hardDisks { try? disk.eject(force: true) } }
            var media = MachineDisplay.Media()
            let failures = MachineDisplay.restoreAuxiliaryMedia(for: model, on: engine, media: &media, defaults: defaults)
            #expect(failures.count == failed.count)
            for index in failed {
                #expect(failures.contains { $0.contains("\(keys[index]): empty.img") })
            }
            #expect((engine.media.hardDisk(id: 1) != nil) == !failed.contains(0))
            #expect((engine.media.cdromDrive?.media != nil) == !failed.contains(1))
            #expect(media.second == (failed.contains(0) ? nil : valid[0]))
            #expect(media.cd == (failed.contains(1) ? nil : valid[1].lastPathComponent))
            for drive in 0..<2 {
                #expect((engine.media.floppyDrives[drive].disk != nil) == !failed.contains(drive + 2))
                #expect(media.floppies[drive] == (failed.contains(drive + 2) ? nil : valid[drive + 2]))
            }
            #expect(!engine.isActive)
        }
        // Missing files remain silently skipped; unsupported floppy drives are not opened.
        defaults.set(directory.appendingPathComponent("missing.img").path, forKey: "SecondDisk.\(model.rawValue)")
        defaults.removeObject(forKey: "CDImage.\(model.rawValue)")
        for drive in 0..<2 { defaults.set(invalid.path, forKey: "Floppy\(drive).\(model.rawValue)") }
        var machine = RememberedMediaMachine()
        machine.hasFloppyDrive = false
        let engine = MachineEmulator(machine: machine, limit: 0, turbo: true)
        var media = MachineDisplay.Media()
        #expect(MachineDisplay.restoreAuxiliaryMedia(for: model, on: engine, media: &media, defaults: defaults).isEmpty)
        #expect(engine.media.hardDisks.isEmpty && media.second == nil && media.cd == nil)
        #expect(engine.media.floppyDrives.allSatisfy { $0.disk == nil })
    }
}
