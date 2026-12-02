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

@MainActor
@Test func restartMenuConfirmationHonorsCancelAndRestart() throws {
    let app = NSApplication.shared
    let previousMenu = app.mainMenu
    defer { app.mainMenu = previousMenu }
    for model in MachineModel.allCases {
        for floppyHeld in [false, true] {
            var rom = [UInt8](repeating: 0, count: model.romSize)
            rom.replaceSubrange(0..<8, with: model == .classic
                ? [0, 0, 0x20, 0, 0, 0x40, 0, 0x10]
                : [0, 0, 0x20, 0, 0x40, 0x80, 0, 0x10])
            var machine: any MediaMachine = model == .classic
                ? try MacintoshClassic(rom: rom) : try Quadra700(rom: rom)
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
                var pressed = false
                var timedOut = false
                let deadline = Date().addingTimeInterval(5)
                let timer = Timer(timeInterval: 0.01, repeats: true) { timer in
                    let finished = MainActor.assumeIsolated {
                        @MainActor func descendants(_ view: NSView) -> [NSView] {
                            [view] + view.subviews.flatMap(descendants)
                        }
                        if let window = app.modalWindow, let content = window.contentView {
                            let views = descendants(content)
                            let labels = views.compactMap { ($0 as? NSTextField)?.stringValue }
                            #expect(labels.contains("Restart without shutting down?"))
                            if let button = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == choice }) {
                                pressed = true
                                button.performClick(nil)
                                return true
                            }
                        }
                        if Date() >= deadline {
                            timedOut = true
                            app.abortModal()
                            return true
                        }
                        return false
                    }
                    if finished { timer.invalidate() }
                }
                RunLoop.main.add(timer, forMode: .modalPanel)
                defer { timer.invalidate() }
                menu.performActionForItem(at: index)
                #expect(pressed && !timedOut, "The expected confirmation button must be presented and pressed")
                #expect(engine.resets == (choice == "Cancel" ? 0 : 1))
                #expect(engine.starts == 0)
                #expect(engine.isActive)
                #expect(engine.media.hardDisks.allSatisfy { !$0.isEjected })
            }
        }
    }
}
