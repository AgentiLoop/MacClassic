import Foundation
import Darwin
import Testing
import CoreImage
import Vision
@testable import MacClassicCore

/// Opt-in: use a fresh disposable image prepared by Tools/build_desktop_import.py.
/// This test writes the supplied image; never point it at a user's working disk.
@Test func guestDesktopImporterRoundTrip() throws {
    let env = ProcessInfo.processInfo.environment
    guard let diskPath = env["MACCLASSIC_IMPORT_TEST_DISK"],
          let romPath = env["MACCLASSIC_IMPORT_TEST_ROM"] else { return }
    let quadra = env["MACCLASSIC_IMPORT_TEST_QUADRA"] == "1"
    let rom = try Array(Data(contentsOf: URL(fileURLWithPath: romPath)))
    let host = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    // Rebuilt source images may already contain the fixtures from an earlier run.
    // Keep names short enough for Finder to show the unique suffix without truncation.
    let suffix = Int.random(in: 10_000_000...99_999_999)
    let folderName = "Import \(suffix)", fileName = "File \(suffix)"
    try FileManager.default.createDirectory(at: host.appendingPathComponent("\(folderName)/Empty"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: host) }
    let file = host.appendingPathComponent("\(folderName)/Hello")
    let data = Data((0..<10000).map { UInt8(truncatingIfNeeded: $0) })
    // A valid resource fork with one TEST/128 resource spanning multiple chunks.
    let header: [UInt8] = [0, 0, 1, 0, 0, 0, 36, 44, 0, 0, 35, 44, 0, 0, 0, 50]
    let map = header + [0, 0, 0, 0, 0, 0, 0, 0, 0, 28, 0, 50,
                        0, 0, 84, 69, 83, 84, 0, 0, 0, 10,
                        0, 128, 255, 255, 0, 0, 0, 0, 0, 0, 0, 0]
    let resource = Data(header + [UInt8](repeating: 0, count: 240) + [0, 0, 35, 40]
                        + (0..<9000).map { UInt8(truncatingIfNeeded: $0 * 3) } + map)
    try data.write(to: file)
    try resource.write(to: URL(fileURLWithPath: file.path + "/..namedfork/rsrc"))
    let finder = Array("TEXTttxt".utf8) + [UInt8](repeating: 0, count: 24)
    let result = file.path.withCString { path in
        finder.withUnsafeBytes { setxattr(path, "com.apple.FinderInfo", $0.baseAddress, 32, 0, 0) }
    }
    #expect(result == 0)
    let standalone = host.appendingPathComponent(fileName)
    try Data("Host to guest copy\r".utf8).write(to: standalone)
    try Data().write(to: host.appendingPathComponent("\(folderName)/Zero"))
    var classic: MacintoshClassic? = quadra ? nil : try MacintoshClassic(rom: rom)
    var q700: Quadra700? = quadra ? try Quadra700(rom: rom) : nil
    if quadra {
        q700!.bus.scsi.attach(try SCSIDisk(writableImageAt: URL(fileURLWithPath: diskPath)), id: 0)
    } else {
        try classic!.bus.scsi.attachWritableDisk(at: URL(fileURLWithPath: diskPath))
    }
    let inbox = quadra ? q700!.bus.scsi.targets[0]!.desktopTransfer : classic!.bus.scsi.disk!.desktopTransfer
    var queued = false, copied = false, collisionQueued = false, collisionRejected = false
    for instruction in 0..<700_000_000 {
        if quadra { try q700!.step() } else { try classic!.step() }
        // Prepared images can retain the guest's improper-shutdown warning. Its timing
        // depends on the guest clock, so press Return periodically until the helper polls.
        if !queued && instruction % 20_000_000 == 10_000_000 {
            if quadra { q700!.bus.adb.key(0x24, down: true) } else { classic!.bus.adb.key(0x24, down: true) }
        }
        if instruction % 20_000_000 == 11_000_000 {
            if quadra { q700!.bus.adb.key(0x24, down: false) } else { classic!.bus.adb.key(0x24, down: false) }
        }
        if instruction % 100_000 == 0 {
            if !queued && inbox.ready {
                print("Guest importer ready at \(instruction) instructions")
                try inbox.enqueue([host.appendingPathComponent(folderName), standalone])
                queued = true
            } else if copied && !collisionQueued && inbox.ready {
                try Data("Must not replace guest file".utf8).write(to: standalone)
                try inbox.enqueue([standalone])
                collisionQueued = true
            }
            if let message = inbox.takeMessage() {
                print(message)
                if message.hasPrefix("Copied") {
                    #expect(!collisionQueued, "Existing guest file was overwritten")
                    copied = true
                }
                if message.hasPrefix("Guest import failed") {
                    if collisionQueued && message.contains("error -48") { collisionRejected = true }
                    else { Issue.record(Comment(rawValue: message)) }
                    break
                }
            }
        }
    }
    if copied {
        var rgba: [UInt8] = []
        let size: (width: Int, height: Int)
        if quadra {
            // Let Finder notice the changed dates or update event without rebooting.
            try q700!.run(instructions: 360_000_000)
            size = q700!.bus.video.renderRGBA(into: &rgba)
        } else {
            // Use the Classic's emulated clock rather than the Quadra's instruction rate.
            let end = classic!.elapsedClocks + 20 * 7_833_600
            while classic!.elapsedClocks < end { try classic!.step() }
            size = (512, 342)
            rgba = classic!.bus.screenPixels().flatMap { [$0, $0, $0, 255] }
        }
        // Chicago 12 labels are misread at native size ("Import i"); enlarge before OCR.
        let image = CIImage(bitmapData: Data(rgba), bytesPerRow: size.width * 4,
                            size: CGSize(width: size.width, height: size.height),
                            format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            .transformed(by: CGAffineTransform(scaleX: 3, y: 3))
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(ciImage: image).perform([request])
        let labels = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        print("Live Desktop labels: \(labels)")
        #expect(labels.contains { $0.contains(folderName) }, "Imported folder is not visible before reboot")
        #expect(labels.contains { $0.contains(fileName) }, "Imported file is not visible before reboot")
    }
    #expect(queued, "Guest helper did not poll")
    #expect(copied, "Guest did not acknowledge successful Desktop copy")
    #expect(collisionRejected, "Guest did not reject the duplicate filename")
    #expect(try Data(contentsOf: file) == data)
    #expect(try Data(contentsOf: URL(fileURLWithPath: file.path + "/..namedfork/rsrc")) == resource)
    print("Final PC: \(String(quadra ? q700!.cpu.programCounter : classic!.cpu.programCounter, radix: 16))")
}
