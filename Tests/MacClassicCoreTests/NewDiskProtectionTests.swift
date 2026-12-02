import AppKit
import Testing
import MacClassicCore
@testable import Classic

private final class NewDiskTestEngine: MachineEngine {
    let machineName = "NewDiskTests-\(UUID().uuidString)"
    let audioSampleRate = 22050.0
    let audioChannels = 1
    var isTurbo = false
    var isActive = false
    var media: any MediaMachine
    var stopReport: [String] { [] }

    init(media: any MediaMachine) { self.media = media }
    func start() {}
    func stopAndWait() -> Bool { true }
    func send(_ input: EmulatorInput) {}
    func apply(_ command: MediaCommand) { media.apply(command) }
    func takeMedia(from other: any MediaMachine) { media.takeMedia(from: other) }
    func collect() -> EmulatorOutput {
        EmulatorOutput(audio: [], video: nil, instructions: 0, pc: 0,
                       drives: DriveStatus(media), reason: nil)
    }
    func saveScreen(to path: String) throws {}
}

@MainActor
@Test func newDiskProtectsEveryMountedImageAndItsAliases() throws {
    _ = NSApplication.shared
    let fm = FileManager.default
    let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: directory) }
    let original = directory.appendingPathComponent("mounted.img")
    let contents = Data(repeating: 0xA5, count: 4096)
    try contents.write(to: original)
    let fileLink = directory.appendingPathComponent("file-link.img")
    let directoryLink = directory.appendingPathComponent("directory-link")
    let hardLink = directory.appendingPathComponent("hard-link.img")
    try fm.createSymbolicLink(at: fileLink, withDestinationURL: original)
    try fm.createSymbolicLink(at: directoryLink, withDestinationURL: directory)
    try fm.linkItem(at: original, to: hardLink)
    let unrelated = directory.appendingPathComponent("unrelated.img")
    try contents.write(to: unrelated)
    let destinations = [original, fileLink, directoryLink.appendingPathComponent("mounted.img"), hardLink]

    for model in MachineModel.allCases {
        var rom = [UInt8](repeating: 0, count: model.romSize)
        rom.replaceSubrange(0..<8, with: model == .classic
            ? [0, 0, 0x20, 0, 0, 0x40, 0, 0x10]
            : [0, 0, 0x20, 0, 0x40, 0x80, 0, 0x10])
        let machine: any MediaMachine = model == .classic
            ? try MacintoshClassic(rom: rom) : try Quadra700(rom: rom)
        let engine = NewDiskTestEngine(media: machine)
        let setup = MachineSetup(model: model, rom: URL(fileURLWithPath: "/unused-test.rom"))
        let display = MachineDisplay(engine: engine, setup: setup, limit: nil, snapshot: nil)
        defer { try? fm.removeItem(at: display.log.url) }

        // Either spelling may have been used when the image was attached.
        for mounted in destinations {
            for slot in 0..<5 {
                display.media = MachineDisplay.Media()
                display.drives = DriveStatus()
                switch slot {
                case 0: display.media.boot = mounted
                case 1: display.media.second = mounted
                case 2, 3: display.media.floppies[slot - 2] = mounted
                default:
                    // CD display names are not paths: use the drive's actual image path.
                    engine.apply(.insertCD(try MediaFile(url: mounted)))
                    display.media.cd = "Mounted disc"
                    display.drives = engine.collect().drives
                }
                for destination in destinations {
                    #expect(display.newDiskWouldReplaceMountedImage(at: destination),
                            "\(model) slot \(slot): \(destination.path) aliases \(mounted.path)")
                }
                #expect(!display.newDiskWouldReplaceMountedImage(at: unrelated))
                #expect(!display.newDiskWouldReplaceMountedImage(at: directory.appendingPathComponent("new.img")))
                engine.apply(.ejectCD)
            }
        }
        display.media = MachineDisplay.Media()
        display.drives = engine.collect().drives
        #expect(!display.newDiskWouldReplaceMountedImage(at: original), "Ejected images may be replaced")
    }
    for destination in destinations { #expect(try Data(contentsOf: destination) == contents) }
}
