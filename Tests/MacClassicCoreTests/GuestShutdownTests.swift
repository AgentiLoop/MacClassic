import Foundation
import Testing
import CoreImage
import Vision
import MacClassicCore

/// Opt-in: a System 7 image with Desktop Import installed. Only a temporary copy is written.
@Test func quadraGuestShutdownUnmountsStartupDisk() throws {
    let env = ProcessInfo.processInfo.environment
    guard let diskPath = env["MACCLASSIC_SHUTDOWN_TEST_DISK"],
          let romPath = env["MACCLASSIC_SHUTDOWN_TEST_ROM"] else { return }
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.copyItem(at: URL(fileURLWithPath: diskPath), to: temporary)
    defer { try? FileManager.default.removeItem(at: temporary) }
    var machine = try Quadra700(rom: Array(Data(contentsOf: URL(fileURLWithPath: romPath))))
    machine.bus.scsi.attach(try SCSIDisk(writableImageAt: temporary), id: 0)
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
    try #require(!machine.bus.powerOffRequested, "Power-off was asserted before Shut Down")
    try #require(!machine.bus.scsi.targets[0]!.canEject, "Startup disk was not mounted")

    // Find the actual guest menu labels rather than assuming their screen positions.
    func label(_ text: String) throws -> CGPoint {
        var rgba: [UInt8] = []
        let size = machine.bus.video.renderRGBA(into: &rgba)
        let image = CIImage(bitmapData: Data(rgba), bytesPerRow: size.width * 4,
                            size: CGSize(width: size.width, height: size.height),
                            format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            .transformed(by: CGAffineTransform(scaleX: 3, y: 3))
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(ciImage: image).perform([request])
        let observations = request.results ?? []
        print("Guest labels: \(observations.compactMap { $0.topCandidates(1).first?.string })")
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first,
                  let range = candidate.string.range(of: text),
                  let box = try candidate.boundingBox(for: range)?.boundingBox else { continue }
            return CGPoint(x: box.midX * Double(size.width), y: (1 - box.midY) * Double(size.height))
        }
        throw NSError(domain: "GuestShutdownTest", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Guest label not found: \(text)"])
    }
    func move(to point: CGPoint, down: Bool) throws {
        // Read the guest's Mouse point (v,h); small ADB deltas avoid acceleration overshoot.
        for _ in 0..<800 {
            let y = Int(Int16(bitPattern: try machine.bus.readWord(at: 0x830)))
            let x = Int(Int16(bitPattern: try machine.bus.readWord(at: 0x832)))
            let dx = Int(point.x) - x, dy = Int(point.y) - y
            if abs(dx) <= 1 && abs(dy) <= 1 { return }
            machine.bus.adb.mouse(dx: max(-2, min(2, dx)), dy: max(-2, min(2, dy)), down: down)
            try machine.run(instructions: 400_000)
        }
        throw NSError(domain: "GuestShutdownTest", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "Guest mouse did not reach menu label"])
    }
    try move(to: label("Special"), down: false)
    machine.bus.adb.mouse(dx: 0, dy: 0, down: true)
    try machine.run(instructions: 2_000_000)
    try move(to: label("Shut Down"), down: true)
    machine.bus.adb.mouse(dx: 0, dy: 0, down: false)
    for _ in 0..<10_000 {
        if machine.bus.powerOffRequested { break }
        try machine.run(instructions: 20_000)
    }
    try #require(machine.bus.powerOffRequested, "Finder did not complete guest shutdown with Desktop Import running")
    #expect(machine.bus.scsi.targets[0]!.canEject, "Power-off occurred before clean disk unmount")
    print("Guest power-off at \(machine.executedInstructions) instructions; disk canEject=\(machine.bus.scsi.targets[0]!.canEject)")
    try machine.bus.scsi.targets[0]!.eject()
    let reopened = try SCSIDisk(writableImageAt: temporary)
    #expect(reopened.canEject, "Clean unmount flags were not persisted")
    defer { try? reopened.eject(force: true) }
    machine.apply(.attachHardDisk(reopened, id: 0))
    machine.apply(.reset)
    try #require(!machine.bus.powerOffRequested, "Reset did not clear guest power-off")
    let restartedInbox = reopened.desktopTransfer
    try #require(!restartedInbox.ready, "Reopened disk reused the previous helper handshake")
    for instruction in 0..<700_000_000 {
        try machine.step()
        if restartedInbox.ready { break }
        if instruction % 20_000_000 == 10_000_000 { machine.bus.adb.key(0x24, down: true) }
        if instruction % 20_000_000 == 11_000_000 { machine.bus.adb.key(0x24, down: false) }
    }
    machine.bus.adb.releaseInput()
    try #require(restartedInbox.ready, "Desktop Import did not restart after guest shutdown")
    #expect(!machine.bus.scsi.targets[0]!.canEject, "Restarted startup disk was not mounted")
    _ = try label("Special")
    print("Quadra reboot after shutdown reached Desktop Import at \(machine.executedInstructions) instructions")
}

/// Opt-in Classic counterpart; the source image must have Desktop Import installed.
@Test(arguments: [false, true])
func classicGuestShutdownUnmountsStartupDisk(viaGuestRestartButton: Bool) throws {
    let env = ProcessInfo.processInfo.environment
    guard let diskPath = env["MACCLASSIC_CLASSIC_SHUTDOWN_TEST_DISK"],
          let romPath = env["MACCLASSIC_CLASSIC_SHUTDOWN_TEST_ROM"] else { return }
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.copyItem(at: URL(fileURLWithPath: diskPath), to: temporary)
    defer { try? FileManager.default.removeItem(at: temporary) }
    var machine = try MacintoshClassic(rom: Array(Data(contentsOf: URL(fileURLWithPath: romPath))))
    try machine.bus.scsi.attachWritableDisk(at: temporary)
    let inbox = machine.bus.scsi.disk!.desktopTransfer
    func advance(_ instructions: Int) throws {
        for _ in 0..<instructions { try machine.step() }
    }
    for instruction in 0..<700_000_000 {
        try machine.step()
        if inbox.ready { break }
        if instruction % 20_000_000 == 10_000_000 { machine.bus.adb.key(0x24, down: true) }
        if instruction % 20_000_000 == 11_000_000 { machine.bus.adb.key(0x24, down: false) }
    }
    machine.bus.adb.releaseInput()
    try #require(inbox.ready, "Desktop Import did not start")
    try advance(10_000_000)
    try #require(!machine.bus.scsi.disk!.canEject, "Startup disk was not mounted")
    func label(_ text: String) throws -> CGPoint {
        let width = machine.bus.displayWidth, height = machine.bus.displayHeight
        let provider = CGDataProvider(data: Data(machine.bus.screenPixels()) as CFData)!
        let frame = CGImage(width: width, height: height, bitsPerComponent: 8,
                            bitsPerPixel: 8, bytesPerRow: width,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let image = CIImage(cgImage: frame).transformed(by: CGAffineTransform(scaleX: 3, y: 3))
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(ciImage: image).perform([request])
        let observations = request.results ?? []
        print("Classic labels: \(observations.compactMap { $0.topCandidates(1).first?.string })")
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first,
                  let range = candidate.string.range(of: text),
                  let box = try candidate.boundingBox(for: range)?.boundingBox else { continue }
            return CGPoint(x: box.midX * Double(width), y: (1 - box.midY) * Double(height))
        }
        throw NSError(domain: "GuestShutdownTest", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Classic label not found: \(text)"])
    }
    func move(to point: CGPoint, down: Bool) throws {
        for _ in 0..<800 {
            let y = Int(Int16(bitPattern: try machine.bus.readWord(at: 0x830)))
            let x = Int(Int16(bitPattern: try machine.bus.readWord(at: 0x832)))
            let dx = Int(point.x) - x, dy = Int(point.y) - y
            if abs(dx) <= 1 && abs(dy) <= 1 { return }
            machine.bus.adb.mouse(dx: max(-2, min(2, dx)), dy: max(-2, min(2, dy)), down: down)
            try advance(100_000)
        }
        throw NSError(domain: "GuestShutdownTest", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "Classic mouse did not reach menu label"])
    }
    try move(to: label("Special"), down: false)
    machine.bus.adb.mouse(dx: 0, dy: 0, down: true)
    try advance(1_000_000)
    try move(to: label("Shut Down"), down: true)
    machine.bus.adb.mouse(dx: 0, dy: 0, down: false)
    // Classic remains in the ROM's interactive safe-to-switch-off dialog, not STOP.
    // Verify the actual shutdown screen and disk state rather than requiring soft power-off.
    try advance(100_000_000)
    print("Classic shutdown PC: \(String(machine.cpu.programCounter, radix: 16)), stopped=\(machine.cpu.isStopped), SR=\(String(machine.cpu.statusRegister, radix: 16)), canEject=\(machine.bus.scsi.disk!.canEject)")
    _ = try label("It is now safe to switch off your Macintosh.")
    _ = try label("Restart")
    #expect(machine.bus.scsi.disk!.canEject, "Classic displayed shutdown before clean disk unmount")
    let restartedInbox: DesktopTransfer
    let commandsBeforeRestart: Int
    if viaGuestRestartButton {
        commandsBeforeRestart = machine.bus.scsi.disk!.commandCount
        restartedInbox = inbox
        try move(to: label("Restart"), down: false)
        machine.bus.adb.mouse(dx: 0, dy: 0, down: true)
        try advance(100_000)
        machine.bus.adb.mouse(dx: 0, dy: 0, down: false)
    } else {
        try machine.bus.scsi.disk!.eject()
        let reopened = try SCSIDisk(writableImageAt: temporary)
        #expect(reopened.canEject, "Classic clean unmount flags were not persisted")
        machine.apply(.attachHardDisk(reopened, id: 0))
        machine.apply(.reset)
        restartedInbox = reopened.desktopTransfer
        commandsBeforeRestart = 0
        try #require(!restartedInbox.ready, "Reopened Classic disk reused the previous helper handshake")
    }
    defer { try? machine.bus.scsi.disk?.eject(force: true) }
    var polledAfterRestart = false
    for instruction in 0..<700_000_000 {
        try machine.step()
        // ready alone can remain true for five seconds after the previous boot.
        if machine.bus.scsi.disk!.commandCount > commandsBeforeRestart,
           machine.bus.scsi.disk!.lastCommand.first == 0xC0, restartedInbox.ready {
            polledAfterRestart = true
            break
        }
        if instruction % 20_000_000 == 10_000_000 { machine.bus.adb.key(0x24, down: true) }
        if instruction % 20_000_000 == 11_000_000 { machine.bus.adb.key(0x24, down: false) }
    }
    machine.bus.adb.releaseInput()
    try #require(polledAfterRestart, "Classic Desktop Import did not poll after restart")
    #expect(!machine.bus.scsi.disk!.canEject, "Restarted Classic startup disk was not mounted")
    #expect(!machine.bus.scsi.disk!.isEjected)
    if viaGuestRestartButton { #expect(machine.bus.scsi.disk!.desktopTransfer === inbox) }
    _ = try label("Special")
    print("Classic reboot (guest button=\(viaGuestRestartButton)) reached Desktop Import at \(machine.executedInstructions) instructions")
}
