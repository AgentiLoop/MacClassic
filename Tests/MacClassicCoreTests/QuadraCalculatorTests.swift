import Foundation
import Testing
import CoreImage
import Vision
import Metal
@testable import MacClassicCore
@testable import M68K

/// The screen after each step of one Calculator session, and where its window opened.
private struct CalculatorSession {
    var frames: [String: DAFB] = [:]
    /// The left edge of the window's frame and the first full row of its title bar.
    var left = 0, top = 0
}

/// The sessions by depth. Filled from three threads.
private final class CalculatorSessions: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [Int: CalculatorSession] = [:]
    private var failures: [String] = []

    func store(_ session: CalculatorSession, depth: Int) { lock.withLock { sessions[depth] = session } }
    func fail(_ message: String) { lock.withLock { failures.append(message) } }
    var result: (sessions: [Int: CalculatorSession], failures: [String]) { lock.withLock { (sessions, failures) } }
}

private struct CalculatorError: Error, CustomStringConvertible {
    let description: String
}

/// The guest text that Vision reads on the screen, with each string's centre in guest pixels.
private func guestText(_ video: DAFB) throws -> [(text: String, centre: CGPoint)] {
    var rgba: [UInt8] = []
    let size = video.renderRGBA(into: &rgba)
    let image = CIImage(bitmapData: Data(rgba), bytesPerRow: size.width * 4,
                        size: CGSize(width: size.width, height: size.height),
                        format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        .transformed(by: CGAffineTransform(scaleX: 3, y: 3))
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    try VNImageRequestHandler(ciImage: image).perform([request])
    return (request.results ?? []).compactMap { observation in
        guard let candidate = observation.topCandidates(1).first else { return nil }
        let box = observation.boundingBox
        return (candidate.string, CGPoint(x: box.midX * Double(size.width), y: (1 - box.midY) * Double(size.height)))
    }
}

/// Palettes.h: SetDepth(MainDevice, depth, 1, 1), called for the guest at one of its event calls.
private func setGuestDepth(_ depth: Int, on machine: inout Quadra700) throws {
    try runToGuestEventCall(&machine)
    let stack = machine.cpu[address: 7]
    let code = stack - 64
    let before = machine.cpu
    try withUnsafeMutablePointer(to: &machine.bus) { base in
        var memory = MC68040TranslatingBus(base: base, cpu: before, supervisor: true)
        try memory.writeWord(0xFFFF, at: stack - 2)
        try memory.writeLong(try memory.readLong(at: 0x08A4), at: stack - 6)
        try memory.writeWord(UInt16(depth), at: stack - 8)
        try memory.writeWord(1, at: stack - 10)
        try memory.writeWord(1, at: stack - 12)
        for (index, word): (Int, UInt16) in [0x303C, 0x0A13, 0xAAA2].enumerated() {
            try memory.writeWord(word, at: code + UInt32(index * 2))
        }
    }
    machine.cpu[address: 7] = stack - 12
    machine.cpu.programCounter = code
    for _ in 0..<40_000_000 {
        try machine.step()
        if machine.cpu.programCounter == code + 6 { break }
    }
    guard machine.cpu.programCounter == code + 6, machine.bus.video.bitsPerPixel == depth else {
        throw CalculatorError(description: "SetDepth(\(depth)) left the screen at \(machine.bus.video.bitsPerPixel) bits")
    }
    machine.cpu = before
}

/// Opens Calculator from the Apple menu and uses it with the mouse and the keypad; returns
/// the screen after each step. Every position is found from the pixels or set exactly, so
/// that sessions in different depths show the same scene.
private func calculatorSession(rom: [UInt8], disk: [UInt8], depth: Int) throws -> CalculatorSession {
    var machine = try Quadra700(rom: rom, monitor: .rgb1024x768, maximumColors: depth == 16 ? .thousands : .millions)
    machine.bus.scsi.attach(try SCSIDisk(image: disk), id: 0)
    var session = CalculatorSession()

    func move(to x: Int, _ y: Int, down: Bool) throws {
        var arrived = false
        for _ in 0..<3000 {
            // Mouse is (v, h) at $830. One count is one pixel; larger steps are accelerated.
            let dy = y - Int(Int16(bitPattern: try machine.bus.readWord(at: 0x830)))
            let dx = x - Int(Int16(bitPattern: try machine.bus.readWord(at: 0x832)))
            // A count still on its way would move the pointer after this returns.
            if dx == 0 && dy == 0 && arrived { return }
            arrived = dx == 0 && dy == 0
            func step(_ distance: Int) -> Int { abs(distance) > 4 ? 2 * distance.signum() : distance.signum() }
            if !arrived { machine.bus.adb.mouse(dx: step(dx), dy: step(dy), down: down) }
            try machine.run(instructions: 400_000)
        }
        throw CalculatorError(description: "the guest mouse did not reach (\(x), \(y))")
    }
    func button(_ down: Bool, settle: Int) throws {
        machine.bus.adb.mouse(dx: 0, dy: 0, down: down)
        try machine.run(instructions: settle)
    }
    func click(_ x: Int, _ y: Int, held: String? = nil) throws {
        try move(to: x, y, down: false)
        try button(true, settle: 2_000_000)
        if let held { session.frames[held] = machine.bus.video }
        try button(false, settle: 4_000_000)
    }
    func park(_ name: String, settle: Int = 8_000_000) throws {
        try move(to: 700, 600, down: false)
        try machine.run(instructions: settle)
        session.frames[name] = machine.bus.video
    }

    // Let the improper-shutdown alert draw before Return answers it.
    try machine.run(instructions: 250_000_000)
    machine.bus.adb.key(0x24, down: true)
    try machine.run(instructions: 1_000_000)
    machine.bus.adb.key(0x24, down: false)
    try machine.run(instructions: 49_000_000)
    try setGuestDepth(depth, on: &machine)
    try machine.run(instructions: 30_000_000)

    try move(to: 26, 10, down: false)
    try button(true, settle: 4_000_000)
    guard let item = try guestText(machine.bus.video).first(where: { $0.text.contains("Calculator") }) else {
        throw CalculatorError(description: "no Calculator in the Apple menu at \(depth) bits")
    }
    // Straight down first: a diagonal crosses into the File menu.
    try move(to: 26, Int(item.centre.y), down: true)
    try move(to: 40, Int(item.centre.y), down: true)
    try button(false, settle: 30_000_000)

    // The window's title bar is the first long black run under the menu bar.
    let opened = machine.bus.video.frame()
    func blackRun(row: Int) -> (start: Int, length: Int) {
        var best = (start: 0, length: 0), start = 0
        for x in 0...opened.width {
            if x < opened.width && opened.pixels[row * opened.width + x] == 0 { continue }
            if x - start > best.length { best = (start, x - start) }
            start = x + 1
        }
        return best
    }
    guard let top = (24..<opened.height - 14).first(where: { blackRun(row: $0).length >= 90 }) else {
        throw CalculatorError(description: "no Calculator window at \(depth) bits")
    }
    // Two rows above its lower edge the bar has neither the close box nor the title.
    let left = blackRun(row: top + 16).start
    session.left = left
    session.top = top

    try park("open")
    try click(left + 40, top + 103, held: "pressed")  // 5
    try click(left + 17, top + 81)                    // 7
    try click(left + 84, top + 81)                    // +
    try click(left + 40, top + 81)                    // 8
    try click(left + 84, top + 129)                   // =
    try park("sum")

    // Drag the window so that it lies across the 2 MB line of the millions raster (row 511).
    try move(to: left + 60, top + 9, down: false)
    try button(true, settle: 2_000_000)
    try move(to: left + 60 - 220, top + 9 + 223, down: true)
    try button(false, settle: 20_000_000)
    try park("moved")
    try click(700, 600)
    try park("inactive", settle: 20_000_000)
    try click(left + 60 - 220, top + 9 + 223)
    try park("active", settle: 20_000_000)

    for key: UInt8 in [0x5C, 0x43, 0x5C, 0x51] {      // keypad 9 * 9 =
        machine.bus.adb.key(key, down: true)
        try machine.run(instructions: 1_500_000)
        machine.bus.adb.key(key, down: false)
        try machine.run(instructions: 3_000_000)
    }
    try machine.run(instructions: 10_000_000)
    session.frames["product"] = machine.bus.video

    // Change the depth under the open window and change it back.
    try setGuestDepth(depth == 8 ? 32 : 8, on: &machine)
    try machine.run(instructions: 40_000_000)
    session.frames["switched"] = machine.bus.video
    try setGuestDepth(depth, on: &machine)
    try machine.run(instructions: 40_000_000)
    session.frames["restored"] = machine.bus.video
    return session
}

/// Opt-in: MACCLASSIC_QUADRA_ROM and MACCLASSIC_QUADRA_DISK, a System 7.5 image with
/// Calculator in its Apple menu; the image is only read. MACCLASSIC_QUADRA_FRAME, a path
/// prefix, also writes every step's screen as a PPM file.
///
/// GitHub issue 1 reports Calculator drawn wrongly at 1024x768 in millions of colours and
/// correctly in 256 and thousands. This uses Calculator in all three depths and requires
/// every step to show the same picture in each, through the CPU decoder and through Metal.
@MainActor @Test func quadraCalculatorDrawsAlikeInEveryColorDepth() throws {
    let env = ProcessInfo.processInfo.environment
    guard let romPath = env["MACCLASSIC_QUADRA_ROM"], let diskPath = env["MACCLASSIC_QUADRA_DISK"] else { return }
    let rom = Array(try Data(contentsOf: URL(fileURLWithPath: romPath)))
    let disk = Array(try Data(contentsOf: URL(fileURLWithPath: diskPath)))
    let depths = [8, 16, 32]
    let collected = CalculatorSessions()
    DispatchQueue.concurrentPerform(iterations: depths.count) { index in
        do {
            collected.store(try calculatorSession(rom: rom, disk: disk, depth: depths[index]), depth: depths[index])
        } catch {
            collected.fail("\(depths[index]) bits: \(error)")
        }
    }
    let (sessions, failures) = collected.result
    try #require(failures.isEmpty, "\(failures)")
    let steps = ["open", "pressed", "sum", "moved", "inactive", "active", "product", "switched", "restored"]
    if let prefix = env["MACCLASSIC_QUADRA_FRAME"] {
        for (depth, session) in sessions {
            for (step, video) in session.frames {
                let frame = video.frame()
                var data = Data("P6\n\(frame.width) \(frame.height)\n255\n".utf8)
                for pixel in frame.pixels {
                    data.append(contentsOf: [UInt8(truncatingIfNeeded: pixel >> 16), UInt8(truncatingIfNeeded: pixel >> 8), UInt8(truncatingIfNeeded: pixel)])
                }
                try data.write(to: URL(fileURLWithPath: "\(prefix).calculator.\(depth).\(step).ppm"))
            }
        }
    }
    let millions = try #require(sessions[32]), indexed = try #require(sessions[8]), thousands = try #require(sessions[16])
    func frame(_ session: CalculatorSession, _ step: String) throws -> DAFB {
        try #require(session.frames[step], "a session lacks \(step)")
    }
    for session in [indexed, thousands] {
        #expect(session.left == millions.left && session.top == millions.top, "Calculator opened elsewhere")
    }
    // The inside of the display, where the digits are: the window's content begins one
    // pixel in and 19 rows under `top`, and the display's frame is (7, 7, 27, 93) there.
    func digits(moved: Bool) -> (x: Range<Int>, y: Range<Int>) {
        let left = millions.left + (moved ? -220 : 0), top = millions.top + (moved ? 223 : 0)
        return (left + 9..<left + 93, top + 27..<top + 45)
    }
    /// The picture under the menu bar and left of the desktop's icons, whose colours and
    /// clock are not Calculator's; `blank` hides the moved window's digits.
    func region(_ video: DAFB, blank: Bool = false) -> [UInt32] {
        var frame = video.frame()
        if blank {
            let hidden = digits(moved: true)
            for y in hidden.y { for x in hidden.x { frame.pixels[y * frame.width + x] = 0 } }
        }
        var pixels: [UInt32] = []
        pixels.reserveCapacity(950 * (frame.height - 20))
        for y in 20..<frame.height { pixels += frame.pixels[(y * frame.width)..<(y * frame.width + 950)] }
        return pixels
    }
    /// Pixels that break a one-to-one mapping of colours between two pictures.
    func recolouringFailures(_ a: [UInt32], _ b: [UInt32]) -> Int {
        var forward: [UInt32: UInt32] = [:], backward: [UInt32: UInt32] = [:], failures = 0
        for (x, y) in zip(a, b) {
            if forward[x, default: y] == y && backward[y, default: x] == x {
                forward[x] = y
                backward[y] = x
            } else {
                failures += 1
            }
        }
        return failures
    }
    /// The black pixels of the display's digits, cut to the rows and columns that have any.
    func shown(_ video: DAFB, moved: Bool) -> [String] {
        let frame = video.frame(), inside = digits(moved: moved)
        let rows = inside.y.map { y in inside.x.map { frame.pixels[y * frame.width + $0] == 0 } }
        let used = (0..<inside.x.count).filter { column in rows.contains { $0[column] } }
        guard let first = used.first, let last = used.last else { return [] }
        return rows.filter { $0.contains(true) }.map { String($0[first...last].map { $0 ? "#" : " " }) }
    }

    for step in steps.dropLast(2) {
        let reference = region(try frame(millions, step))
        #expect(recolouringFailures(region(try frame(indexed, step)), reference) == 0, "\(step) differs between 256 colours and millions")
        #expect(recolouringFailures(region(try frame(thousands, step)), reference) == 0, "\(step) differs between thousands and millions")
    }
    // A depth changed under the open window shows what a session begun in that depth shows.
    // The thousands ROM has no millions mode, so that session changes to 256 colours too.
    // The digits are left out: the first text after a change of depth loads its font
    // again, and that has overwritten the string Calculator had just passed to
    // StringWidth, so that DrawString drew nothing (seen from millions to 256 colours).
    #expect(region(try frame(indexed, "switched"), blank: true) == region(try frame(millions, "product"), blank: true))
    #expect(region(try frame(thousands, "switched"), blank: true) == region(try frame(indexed, "product"), blank: true))
    #expect(region(try frame(millions, "switched"), blank: true) == region(try frame(indexed, "product"), blank: true))
    for session in [indexed, thousands, millions] {
        #expect(region(try frame(session, "restored"), blank: true) == region(try frame(session, "product"), blank: true))
        // The pressed key is drawn inverted, and the sums are right: 57 + 8 and 9 * 9.
        #expect(region(try frame(session, "pressed")) != region(try frame(session, "open")))
        #expect(shown(try frame(session, "sum"), moved: false) == [
            "  ##  #####",
            " #    #    ",
            "#     #### ",
            "####      #",
            "#   #     #",
            "#   # #   #",
            " ###   ### "])
        #expect(shown(try frame(session, "product"), moved: true) == [
            " ###    #",
            "#   #  ##",
            "#   #   #",
            " ###    #",
            "#   #   #",
            "#   #   #",
            " ###    #"])
    }
    let title = try guestText(try frame(millions, "open")).map(\.text)
    #expect(title.contains { $0.contains("Calculator") }, "\(title)")

    // The window's host path: Metal decodes the same packed pixels to the same colours.
    let renderer = try MetalFramebufferRenderer(device: try #require(MTLCreateSystemDefaultDevice()))
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1024, height: 768, mipmapped: false)
    descriptor.usage = [.renderTarget]
    descriptor.storageMode = .shared
    let texture = try #require(renderer.device.makeTexture(descriptor: descriptor))
    var presented = [UInt32](repeating: 0, count: 1024 * 768)
    for depth in depths {
        for step in steps {
            let video = try frame(try #require(sessions[depth]), step)
            let command = try #require(renderer.queue.makeCommandBuffer())
            #expect(renderer.encode(PackedFramebuffer(video), into: texture, command: command))
            command.commit()
            command.waitUntilCompleted()
            presented.withUnsafeMutableBytes {
                texture.getBytes($0.baseAddress!, bytesPerRow: 1024 * 4, from: MTLRegionMake2D(0, 0, 1024, 768), mipmapLevel: 0)
            }
            let expected = video.frame().pixels
            let differing = zip(presented, expected).filter { UInt32(littleEndian: $0) & 0xFFFFFF != $1 }.count
            #expect(differing == 0, "Metal shows \(differing) other pixels for \(step) at \(depth) bits")
        }
    }
    print("Calculator at 1024x768: \(steps.count) steps alike in 256, thousands and millions of colours")
}
