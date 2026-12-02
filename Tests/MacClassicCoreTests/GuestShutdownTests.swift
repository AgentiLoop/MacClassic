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
    try reopened.eject()
}
