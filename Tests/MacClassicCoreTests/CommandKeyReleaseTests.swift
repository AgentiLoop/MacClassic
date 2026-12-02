import AppKit
import Testing
import CoreImage
import Vision
import MacClassicCore
@testable import Classic

/// AppKit does not dispatch a key's release while Command is down. The guest must still
/// get it: otherwise the letter of every Command shortcut stays held in the guest, whose
/// keyboard takes no second press of a held key, so the same shortcut does nothing the
/// next time.
///
/// The window here is never shown and never the key window, so the application
/// dispatches no key event to it at all: every release counted below came through the
/// view's own monitor.
@MainActor @Test func keyReleasedWhileCommandIsDownReachesTheGuest() throws {
    let app = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 64, height: 48),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let view = PixelView()
    window.contentView = view
    window.makeFirstResponder(view)
    var keys: [String] = []
    view.onKey = { code, down in keys.append("\(code) \(down ? "down" : "up")") }
    func event(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags, code: UInt16) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil, characters: "o",
                                      charactersIgnoringModifiers: "o", isARepeat: false, keyCode: code))
    }

    // Command-O with the letter released first, as people type it; then once more.
    for _ in 0..<2 {
        #expect(view.performKeyEquivalent(with: try event(.keyDown, .command, code: 31)))
        app.sendEvent(try event(.keyUp, .command, code: 31))
    }
    #expect(keys == ["31 down", "31 up", "31 down", "31 up"])

    // A release without Command is the application's to dispatch: not sent twice.
    keys = []
    app.sendEvent(try event(.keyUp, [], code: 31))
    app.sendEvent(try event(.keyUp, .shift, code: 31))
    #expect(keys.isEmpty)

    // Nor one for another window, or while something else in this window has the keys.
    let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 64, height: 48),
                         styleMask: [.titled], backing: .buffered, defer: false)
    other.isReleasedWhenClosed = false
    let elsewhere = try #require(NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: .command,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: other.windowNumber, context: nil,
        characters: "o", charactersIgnoringModifiers: "o", isARepeat: false, keyCode: 31))
    app.sendEvent(elsewhere)
    window.makeFirstResponder(nil)
    app.sendEvent(try event(.keyUp, .command, code: 31))
    #expect(keys.isEmpty)

    // A view that is no longer in a window hears nothing more.
    window.makeFirstResponder(view)
    window.contentView = NSView()
    app.sendEvent(try event(.keyUp, .command, code: 31))
    #expect(keys.isEmpty)
}

/// Opt-in: events stay inside this process; the window is never shown or activated.
/// Only a temporary copy of the System 7 image with Desktop Import is written.
@MainActor @Test(arguments: [false, true])
func quadraFinderCommandShortcutsCanBeRepeated(turbo: Bool) throws {
    let env = ProcessInfo.processInfo.environment
    guard let diskPath = env["MACCLASSIC_COMMAND_TEST_DISK"],
          let romPath = env["MACCLASSIC_QUADRA_ROM"],
          let volumeName = env["MACCLASSIC_COMMAND_TEST_VOLUME"] else { return }
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.copyItem(at: URL(fileURLWithPath: diskPath), to: temporary)
    defer { try? FileManager.default.removeItem(at: temporary) }
    var machine = try Quadra700(rom: Array(Data(contentsOf: URL(fileURLWithPath: romPath))))
    machine.bus.scsi.attach(try SCSIDisk(writableImageAt: temporary), id: 0)
    defer { try? machine.bus.scsi.targets[0]?.eject(force: true) }
    let inbox = machine.bus.scsi.targets[0]!.desktopTransfer
    for instruction in 0..<700_000_000 {
        try machine.step()
        if inbox.ready { break }
        if instruction % 20_000_000 == 10_000_000 { machine.bus.adb.key(0x24, down: true) }
        if instruction % 20_000_000 == 11_000_000 { machine.bus.adb.key(0x24, down: false) }
    }
    machine.bus.adb.releaseInput()
    try #require(inbox.ready, "Desktop Import did not start")
    try machine.run(instructions: 60_000_000)

    let app = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 64, height: 48),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let view = PixelView()
    window.contentView = view
    window.makeFirstResponder(view)
    var pending: [(UInt8, Bool)] = []
    var engine: MachineEmulator<Quadra700>?
    view.onKey = { code, down in
        if let engine { engine.send(.key(code, down)) }
        else { pending.append((code, down)) }
    }
    defer { window.contentView = NSView(); window.close() }
    func advance() throws {
        if let engine {
            let target = engine.collect().instructions + 2_000_000
            let deadline = ProcessInfo.processInfo.systemUptime + 10
            while ProcessInfo.processInfo.systemUptime < deadline {
                let output = engine.collect()
                try #require(output.reason == nil, "Worker stopped: \(output.reason ?? "")")
                if output.instructions >= target { return }
                Thread.sleep(forTimeInterval: 0.002)
            }
            try #require(engine.collect().instructions >= target, "Worker did not advance within ten seconds")
            return
        }
        for (code, down) in pending { machine.bus.adb.key(code, down: down) }
        pending.removeAll()
        try machine.run(instructions: 2_000_000)
    }
    func event(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags,
               code: UInt16, characters: String = "") throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code))
    }
    func shortcut(_ code: UInt16, _ characters: String) throws {
        view.flagsChanged(with: try event(.flagsChanged, .command, code: 55))
        try advance()
        try #require(view.performKeyEquivalent(with: event(.keyDown, .command, code: code, characters: characters)))
        try advance()
        app.sendEvent(try event(.keyUp, .command, code: code, characters: characters))
        try advance()
        view.flagsChanged(with: try event(.flagsChanged, [], code: 55))
        try advance()
    }
    func labels() throws -> [(String, CGPoint)] {
        // Inspect machine state only after the worker has relinquished ownership.
        if let engine { try #require(engine.stopAndWait()) }
        defer { engine?.start() }
        var rgba: [UInt8] = []
        let size = (engine?.machine.bus.video ?? machine.bus.video).renderRGBA(into: &rgba)
        let image = CIImage(bitmapData: Data(rgba), bytesPerRow: size.width * 4,
            size: CGSize(width: size.width, height: size.height), format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB())
            .transformed(by: CGAffineTransform(scaleX: 3, y: 3))
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(ciImage: image).perform([request])
        let result = (request.results ?? []).compactMap { observation -> (String, CGPoint)? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let box = observation.boundingBox
            return (candidate.string, CGPoint(x: box.midX * Double(size.width),
                                               y: (1 - box.midY) * Double(size.height)))
        }
        print("Shortcut guest labels: \(result.map { $0.0 })")
        return result
    }
    // Close saved windows and select the startup disk's desktop label.
    for _ in 0..<5 { try shortcut(13, "w") }
    let desktop = try labels()
    try #require(!desktop.contains { $0.0.contains("MB in disk") })
    let point = try #require(desktop.first { $0.0 == volumeName }?.1,
                             "Startup disk desktop label not found")
    var reached = false
    for _ in 0..<800 {
        let y = Int(Int16(bitPattern: try machine.bus.readWord(at: 0x830)))
        let x = Int(Int16(bitPattern: try machine.bus.readWord(at: 0x832)))
        let dx = Int(point.x) - x, dy = Int(point.y) - y
        if abs(dx) <= 1 && abs(dy) <= 1 { reached = true; break }
        machine.bus.adb.mouse(dx: max(-2, min(2, dx)), dy: max(-2, min(2, dy)), down: false)
        try machine.run(instructions: 400_000)
    }
    try #require(reached, "Guest mouse did not reach startup disk")
    machine.bus.adb.mouse(dx: 0, dy: 0, down: true)
    try machine.run(instructions: 2_000_000)
    machine.bus.adb.mouse(dx: 0, dy: 0, down: false)
    try machine.run(instructions: 2_000_000)
    // Boot and pointer positioning above are fixture setup. All shortcut input below
    // crosses the production worker queue, at both normal speed and turbo speed.
    let pramKey = "PRAM.\(Quadra700.displayName)"
    let savedPRAM = UserDefaults.standard.object(forKey: pramKey)
    engine = MachineEmulator(machine: machine, limit: nil, turbo: turbo)
    defer {
        if let engine { #expect(engine.stopAndWait()) }
        if let savedPRAM { UserDefaults.standard.set(savedPRAM, forKey: pramKey) }
        else { UserDefaults.standard.removeObject(forKey: pramKey) }
    }
    engine?.start()
    try advance()
    for attempt in 1...2 {
        try shortcut(31, "o")
        try #require(try labels().contains { $0.0.contains("MB in disk") },
                     "Command-O failed on attempt \(attempt)")
        try shortcut(13, "w")
        try #require(try !labels().contains { $0.0.contains("MB in disk") },
                     "Command-W failed on attempt \(attempt)")
    }
    #expect(!window.isVisible)
}

