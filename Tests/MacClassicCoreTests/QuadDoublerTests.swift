import AppKit
import Testing
@testable import MacClassicCore
@testable import Classic

/// A QuadDoubler runs twice the instructions in the same emulated time: the VIAs, the
/// frame and the clock see half of what the stock processor's instruction count gives.
@Test func quadDoublerRunsTwoInstructionsForEachOfTheStockProcessor() throws {
    // A ROM of zeros is ORI.B #0,D0 over and over, starting at address 0.
    let rom = [UInt8](repeating: 0, count: Quadra700Bus.romSize)
    var stock = try Quadra700(rom: rom)
    var stepped = try Quadra700(rom: rom, processor: .quadDoubler)
    // Timer 2 counts VIA ticks down from $FFFF.
    for register in [VIA6522.Register.t2cl, .t2ch] {
        stock.bus.via1.write(0xFF, to: register)
        stepped.bus.via1.write(0xFF, to: register)
    }
    var batched = stepped
    #expect(stock.processor == .mc68040 && stepped.processor == .quadDoubler)
    let frames = 3
    let instructions = Int(Quadra700.instructionsPerFrame) * frames + 7 * Quadra700.instructionsPerVIATick
    try stock.run(instructions: instructions)
    for _ in 0..<instructions * 2 { try stepped.step() }
    for slice in [1, 49, 50, 51, instructions * 2 - 151] { try batched.run(instructions: slice) }
    #expect(stepped.executedInstructions == UInt64(instructions * 2))
    #expect(batched.executedInstructions == stepped.executedInstructions)
    for doubled in [stepped, batched] {
        #expect(doubled.bus.via1 == stock.bus.via1 && doubled.bus.via2 == stock.bus.via2)
        #expect(doubled.bus.easc == stock.bus.easc)
        #expect(doubled.bus.video == stock.bus.video)
    }
    let ticks = instructions / Quadra700.instructionsPerVIATick
    #expect(abs(Int(0xFFFF - stock.bus.via1.timer2Counter) - ticks) <= 2)
}

/// The window paces every Quadra in the stock processor's instructions, so that a frame
/// and a second are the same length of emulated time with either processor.
@Test func quadDoublerKeepsTheWindowsUnitsOfTime() throws {
    let rom = [UInt8](repeating: 0, count: Quadra700Bus.romSize)
    var machine = try Quadra700(rom: rom, processor: .quadDoubler)
    try machine.advance(units: Quadra700.unitsPerFrame)
    #expect(machine.elapsedUnits == Quadra700.unitsPerFrame)
    #expect(machine.executedInstructions == Quadra700.instructionsPerFrame * 2)
    var stock = try Quadra700(rom: rom)
    try stock.advance(units: Quadra700.unitsPerFrame)
    #expect(stock.executedInstructions == Quadra700.instructionsPerFrame)
    #expect(machine.bus.via1 == stock.bus.via1)
}

@Test func onlyTheQuadraHasAProcessorUpgrade() {
    #expect(MachineModel.quadra700.cpuUpgrade?.short == "QuadDoubler")
    #expect(MachineModel.classic.cpuUpgrade == nil)
}

/// A machine that has stopped, as the window sees one it is about to replace.
private final class StoppedEngine: MachineEngine {
    let machineName = Quadra700.displayName
    let audioSampleRate = 22050.0
    let audioChannels = 2
    var isTurbo = false
    var isActive = false
    var media: any MediaMachine
    var stopReport: [String] { [] }

    init(media: any MediaMachine) { self.media = media }
    func start() { isActive = true }
    func stopAndWait() -> Bool { isActive = false; return true }
    func send(_ input: EmulatorInput) {}
    func apply(_ command: MediaCommand) { media.apply(command) }
    func takeMedia(from other: any MediaMachine) { media.takeMedia(from: other) }
    func collect() -> EmulatorOutput {
        EmulatorOutput(audio: [], video: nil, instructions: 0, pc: 0, drives: DriveStatus(media), reason: nil)
    }
    func saveScreen(to path: String) throws {}
}

/// Machine > Sonnet QuadDoubler asks, then builds the Quadra again around the other
/// processor with the disks still in their drives. The Classic has no such item to choose.
@MainActor
@Test func quadDoublerMenuItemRebuildsTheQuadraAfterAsking() throws {
    let app = NSApplication.shared
    let previousMenu = app.mainMenu
    defer { app.mainMenu = previousMenu }
    // A ROM that passes the checksum and runs ORI.B #0,D0 from address 0.
    var rom = [UInt8](repeating: 0, count: Quadra700Bus.romSize)
    rom[3] = 1
    rom[9] = 1
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("QuadDoublerTests-\(UUID().uuidString).rom")
    try Data(rom).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    // The window remembers what it ran; leave the test runner's preferences as they were.
    let defaults = UserDefaults.standard
    let keys = ["Machine", "ROM.quadra700", "RecentROMs", "CPUUpgrade.quadra700", "CPUUpgrade.classic", "PRAM.\(Quadra700.displayName)"]
    let saved = keys.map { defaults.object(forKey: $0) }
    defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }

    var machine = try Quadra700(rom: rom)
    var image = [UInt8](repeating: 0, count: 4096)
    image[1024] = 0x42; image[1025] = 0x44
    machine.attachHardDisk(try SCSIDisk(image: image), id: 0)
    let display = MachineDisplay(engine: StoppedEngine(media: machine), setup: MachineSetup(model: .quadra700, rom: url),
                                 limit: nil, snapshot: nil)
    defer {
        _ = display.engine.stopAndWait()
        try? FileManager.default.removeItem(at: display.log.url)
    }
    display.runAlert = { _ in .alertSecondButtonReturn }
    display.buildMenu()
    let item = display.upgradeItem
    #expect(item.menu?.title == "Machine" && item.target === display)
    #expect(display.validateMenuItem(item))
    #expect(item.title == "Sonnet QuadDoubler (50 MHz 68040)" && item.state == .off)

    var asked = [String]()
    display.runAlert = { asked.append($0.messageText); return .alertSecondButtonReturn }
    display.toggleCPUUpgrade()
    #expect(asked == ["Fit the QuadDoubler and restart the Macintosh?"])
    #expect(!display.setup.cpuUpgrade && display.engine is StoppedEngine)

    display.runAlert = { asked.append($0.messageText); return .alertFirstButtonReturn }
    display.toggleCPUUpgrade()
    #expect(display.setup.cpuUpgrade && display.upgradeName == "QuadDoubler")
    #expect(display.engine.isActive)
    #expect(display.window.title.hasPrefix("Quadra 700 + QuadDoubler"))
    #expect(display.validateMenuItem(item) && item.state == .on)
    #expect(display.engine.stopAndWait())
    let fitted = try #require(display.engine.media as? Quadra700)
    #expect(fitted.processor == .quadDoubler)
    #expect(fitted.hardDisk(id: 0) != nil)

    display.toggleCPUUpgrade()
    #expect(asked.last == "Take out the QuadDoubler and restart the Macintosh?")
    #expect(!display.setup.cpuUpgrade && display.upgradeName == nil)
    #expect(display.engine.stopAndWait())
    #expect((display.engine.media as? Quadra700)?.processor == .mc68040)
    #expect(display.engine.media.hardDisk(id: 0) != nil)

    let classic = MachineDisplay(engine: StoppedEngine(media: machine),
                                 setup: MachineSetup(model: .classic, rom: url), limit: nil, snapshot: nil)
    defer { try? FileManager.default.removeItem(at: classic.log.url) }
    classic.runAlert = { asked.append($0.messageText); return .alertFirstButtonReturn }
    let count = asked.count
    #expect(!classic.validateMenuItem(classic.upgradeItem))
    classic.toggleCPUUpgrade()
    #expect(asked.count == count && !classic.setup.cpuUpgrade)
}
