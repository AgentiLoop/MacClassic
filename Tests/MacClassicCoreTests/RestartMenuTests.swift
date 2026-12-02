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

/// A machine that never runs: the reset vectors alone satisfy the ROM checks.
func idleMachine(_ model: MachineModel) throws -> any MediaMachine {
    var rom = [UInt8](repeating: 0, count: model.romSize)
    switch model {
    case .classic:
        rom.replaceSubrange(0..<8, with: [0, 0, 0x20, 0, 0, 0x40, 0, 0x10])
        return try MacintoshClassic(rom: rom)
    case .classicII:
        rom.replaceSubrange(0..<8, with: [0, 0, 0x20, 0, 0, 0xA0, 0, 0x10])
        return try MacintoshClassicII(rom: rom)
    case .quadra700:
        rom.replaceSubrange(0..<8, with: [0, 0, 0x20, 0, 0x40, 0x80, 0, 0x10])
        return try Quadra700(rom: rom)
    }
}

/// Runs `body` with the display's alerts answered by the button titled `button`, in place
/// of a modal session. Returns what each alert said; one without that button says so and
/// is answered as an aborted session.
@MainActor
private func answering(_ display: MachineDisplay, with button: String, _ body: () -> Void) -> [String] {
    var shown = [String]()
    let previous = display.runAlert
    defer { display.runAlert = previous }
    display.runAlert = { alert in
        guard let index = alert.buttons.firstIndex(where: { $0.title == button }) else {
            shown.append("\(alert.messageText) [no \(button) button]")
            return .abort
        }
        shown.append(alert.messageText)
        return NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index)
    }
    body()
    return shown
}

@MainActor
@Test func restartMenuStartsWorkerBeforeWindowObservesStop() throws {
    _ = NSApplication.shared
    for model in MachineModel.allCases {
        let engine = RestartMenuEngine(media: try idleMachine(model))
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

@MainActor
@Test func restartMenuConfirmationHonorsCancelAndRestart() throws {
    let app = NSApplication.shared
    let previousMenu = app.mainMenu
    defer { app.mainMenu = previousMenu }
    for model in MachineModel.allCases {
        for floppyHeld in [false, true] {
            var machine = try idleMachine(model)
            if !floppyHeld {
                var bytes = [UInt8](repeating: 0, count: 4096)
                bytes[1024] = 0x42; bytes[1025] = 0x44
                machine.attachHardDisk(try SCSIDisk(image: bytes, writable: true), id: 0)
            }
            let engine = RestartMenuEngine(media: machine)
            engine.isActive = true
            let setup = MachineSetup(model: model, rom: URL(fileURLWithPath: "/unused-test.rom"))
            let display = MachineDisplay(engine: engine, setup: setup, limit: nil, snapshot: nil)
            defer {
                for disk in engine.media.hardDisks { try? disk.eject(force: true) }
                try? FileManager.default.removeItem(at: display.log.url)
            }
            display.drives = engine.collect().drives
            display.drives.floppyHeld = [floppyHeld, false]
            #expect(display.drives.disksClean == floppyHeld)
            display.buildMenu()
            let menu = try #require(app.mainMenu?.items.compactMap(\.submenu).first { $0.title == "Machine" })
            let index = menu.indexOfItem(withTitle: "Restart Macintosh")
            try #require(index >= 0)
            let item = menu.item(at: index)!
            #expect(item.target === display)
            #expect(item.keyEquivalent == "r")
            #expect(item.keyEquivalentModifierMask == [.control, .command])
            #expect(display.validateMenuItem(item))

            for choice in ["Cancel", "Restart"] {
                let shown = answering(display, with: choice) { menu.performActionForItem(at: index) }
                #expect(shown == ["Restart without shutting down?"])
                #expect(engine.resets == (choice == "Cancel" ? 0 : 1))
                #expect(engine.starts == 0)
                #expect(engine.isActive)
                #expect(engine.media.hardDisks.allSatisfy { !$0.isEjected })
            }
        }
    }
}

/// Quit and the model switch both close the machine through `closeMachine`.
@MainActor
@Test func unsafeClosePreservesDisksOnCancelAndReleasesThemOnConfirmation() throws {
    _ = NSApplication.shared
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    // HFS volumes whose attributes do not record a clean unmount.
    let urls = try (0...1).map { id in
        let url = directory.appendingPathComponent("disk\(id).img")
        var bytes = Data(repeating: UInt8(id + 1), count: 4096)
        bytes[1024] = 0x42; bytes[1025] = 0x44
        bytes[1034] = 0; bytes[1035] = 0
        try bytes.write(to: url)
        return url
    }
    for model in MachineModel.allCases {
        for wasRunning in [false, true] {
            for verb in ["Quit", "Switch"] {
                var machine = try idleMachine(model)
                for id in 0...1 { machine.attachHardDisk(try SCSIDisk(writableImageAt: urls[id]), id: id) }
                let engine = RestartMenuEngine(media: machine)
                engine.isActive = wasRunning
                let setup = MachineSetup(model: model, rom: URL(fileURLWithPath: "/unused-test.rom"))
                let display = MachineDisplay(engine: engine, setup: setup, limit: nil, snapshot: nil)
                defer {
                    for disk in engine.media.hardDisks { try? disk.eject(force: true) }
                    try? FileManager.default.removeItem(at: display.log.url)
                }
                // Leave the UI snapshot clean: the close decision must inspect the stopped machine.
                display.drives.disksClean = true
                for choice in ["Return to Mac", "\(verb) Anyway (Unsafe)"] {
                    var forced: Bool?
                    let shown = answering(display, with: choice) { forced = display.closeMachine(verb: verb) }
                    #expect(shown == ["Shut down the emulated Mac first"])
                    let cancelled = choice == "Return to Mac"
                    #expect(forced == (cancelled ? nil : true))
                    #expect(engine.isActive == (cancelled && wasRunning))
                    #expect(engine.starts == (wasRunning ? 1 : 0))
                    #expect(engine.resets == 0)
                    for id in 0...1 {
                        var disk = try #require(engine.media.hardDisk(id: id))
                        #expect(disk.isEjected == !cancelled)
                        if cancelled {
                            #expect(throws: SCSIDisk.ImageError.imageInUse) { try SCSIDisk(writableImageAt: urls[id]) }
                            #expect(disk.execute([8, 0, 0, 0, 1, 0]).data == [UInt8](repeating: UInt8(id + 1), count: 512))
                        } else {
                            var reopened = try SCSIDisk(writableImageAt: urls[id])
                            defer { try? reopened.eject(force: true) }
                            #expect(reopened.execute([8, 0, 0, 0, 1, 0]).data == [UInt8](repeating: UInt8(id + 1), count: 512))
                            #expect(!reopened.canEject, "An unsafe close must not pretend the guest unmounted its volume")
                        }
                    }
                }
            }
        }
    }
}
