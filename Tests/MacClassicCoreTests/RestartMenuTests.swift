import AppKit
import Testing
import MacClassicCore
@testable import Classic

private final class RestartMenuEngine: MachineEngine {
    let machineName = "RestartMenuTests-\(UUID().uuidString)"
    let audioSampleRate = 22050.0
    let audioChannels = 1
    var isTurbo = true
    var isActive = false
    var starts = 0
    var resets = 0
    var media: any MediaMachine
    var stopReport: [String] { [] }

    init(media: any MediaMachine) { self.media = media }
    func start() { starts += 1; isActive = true }
    func stopAndWait() -> Bool { isActive = false; return true }
    func send(_ input: EmulatorInput) {}
    func apply(_ command: MediaCommand) {
        if case .reset = command { resets += 1 }
        media.apply(command)
    }
    func takeMedia(from other: any MediaMachine) { media.takeMedia(from: other) }
    func collect() -> EmulatorOutput {
        EmulatorOutput(audio: [], video: nil, instructions: 0, pc: 0,
                       drives: DriveStatus(media), reason: isActive ? nil : "stopped")
    }
    func saveScreen(to path: String) throws {}
}

@MainActor
@Test func restartMenuStartsWorkerBeforeWindowObservesStop() throws {
    _ = NSApplication.shared
    for model in MachineModel.allCases {
        var rom = [UInt8](repeating: 0, count: model.romSize)
        rom.replaceSubrange(0..<8, with: model == .classic
            ? [0, 0, 0x20, 0, 0, 0x40, 0, 0x10]
            : [0, 0, 0x20, 0, 0x40, 0x80, 0, 0x10])
        let machine: any MediaMachine = model == .classic
            ? try MacintoshClassic(rom: rom) : try Quadra700(rom: rom)
        let engine = RestartMenuEngine(media: machine)
        let setup = MachineSetup(model: model, rom: URL(fileURLWithPath: "/unused-test.rom"))
        let display = MachineDisplay(engine: engine, setup: setup, limit: nil, snapshot: nil)
        defer { try? FileManager.default.removeItem(at: display.log.url) }
        display.drives = engine.collect().drives
        #expect(display.stopped == nil)
        #expect(!engine.isActive)

        display.restartMachine()
        #expect(engine.resets == 1)
        #expect(engine.starts == 1, "An inactive worker must restart even before the window observes its stop")
        #expect(engine.isActive)
        #expect(display.stopped == nil)

        // A reset while already running must not launch a second emulation thread.
        engine.isActive = true
        let startsBeforeRunningReset = engine.starts
        display.restartMachine()
        #expect(engine.resets == 2)
        #expect(engine.starts == startsBeforeRunningReset)
    }
}
