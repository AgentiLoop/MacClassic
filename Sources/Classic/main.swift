import AppKit
import MacClassicCore
import Darwin

func hex(_ value: UInt32) -> String { String(format: "%08X", value) }

func report(_ machine: MacintoshClassic) {
    print("PC=\(hex(machine.cpu.programCounter)) SSP=\(hex(machine.cpu.supervisorStackPointer)) SR=\(hex(UInt32(machine.cpu.statusRegister)))")
    print("instructions=\(machine.executedInstructions) clocks=\(machine.elapsedClocks) overlay=\(machine.bus.overlayEnabled) stopped=\(machine.cpu.isStopped)")
    let via = machine.bus.via
    print(String(format: "VIA ORA=%02X DDRA=%02X ORB=%02X DDRB=%02X ACR=%02X PCR=%02X IER=%02X IFR=%02X T1=%04X T2=%04X",
                 via.outputA, via.directionA, via.outputB, via.directionB, via.auxiliaryControl,
                 via.peripheralControl, via.interruptEnable, via.interruptFlags, via.timer1Counter, via.timer2Counter))
    if let disk = machine.bus.scsi.disk {
        print("SCSI commands=\(disk.commandCount) bytesRead=\(disk.bytesRead) bytesWritten=\(disk.bytesWritten) lastCDB=\(disk.lastCommand.map { String(format: "%02X", $0) }.joined(separator: " "))")
        var scsi = machine.bus.scsi
        print("SCSI ICR=\(hex(UInt32(scsi.read(.initiatorCommand)))) mode=\(hex(UInt32(scsi.mode))) TCR=\(hex(UInt32(scsi.targetCommand))) bus=\(hex(UInt32(scsi.read(.busStatus)))) status=\(hex(UInt32(scsi.read(.busAndStatus))))")
    }
    for index in 0..<8 {
        print("D\(index)=\(hex(machine.cpu[data: index])) A\(index)=\(hex(machine.cpu[address: index]))")
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
var positional: [String] = []
var display = false
var snapshot: String?
var diskPath: String?
var writableDisk = false
var noDisk = false
var machineName: String?
let usage = "Usage: Classic [ROM path] [instruction limit: default unlimited with --display, otherwise 100000; 0 = unlimited] [--machine classic|classic2|quadra700] [--disk image (read-only) | --writable-disk working-copy.img | --no-disk (with --display: do not attach the startup disk last used)] [--display] [--resolution 512x342|640x480|800x600|1024x768] [--thousands | --millions (Quadra 1024x768 maximum colors; default millions)] [--floppy image] [--floppy2 image] [--cd image] [--second-disk image] [--turbo (with --display: start unthrottled; Control-Command-T toggles)] [--cpu-upgrade (Quadra 700: Sonnet QuadDoubler, a 50 MHz 68040)] [--snapshot path.png]\nWithout a ROM path the ROM last used in a window is used; with --display and none remembered, a file panel asks. Without --machine a ROM path decides by the file's size (512 KiB Classic, or Classic II by its checksum 3193670E; 1 MiB Quadra 700). With no arguments at all a window opens with the machine used last."
var resolution: String?
var maximumColors: Quadra700.MaximumColors?
var turbo = false
var cpuUpgrade = false
var floppyPaths = [String?](repeating: nil, count: FloppyPort.driveCount)
var cdPath: String?
var secondDiskPath: String?
var index = 0
while index < arguments.count {
    switch arguments[index] {
    case "--machine":
        index += 1
        guard index < arguments.count, MachineModel(rawValue: arguments[index]) != nil else {
            print("--machine requires classic, classic2 or quadra700.")
            exit(2)
        }
        machineName = arguments[index]
    case "--help", "-h":
        print(usage)
        exit(0)
    case "--display": display = true
    case "--turbo": turbo = true
    case "--cpu-upgrade": cpuUpgrade = true
    case "--thousands", "--millions":
        guard maximumColors == nil else {
            print("Choose only one of --thousands or --millions.")
            exit(2)
        }
        maximumColors = arguments[index] == "--thousands" ? .thousands : .millions
    case "--resolution":
        index += 1
        guard index < arguments.count, ["512x342", "640x480", "800x600", "1024x768"].contains(arguments[index]) else {
            print("--resolution requires 512x342, 640x480, 800x600 or 1024x768 (availability depends on machine).")
            exit(2)
        }
        resolution = arguments[index]
    case "--no-disk": noDisk = true
    case "--disk", "--writable-disk":
        guard diskPath == nil else {
            print("Choose exactly one --disk or --writable-disk image.")
            exit(2)
        }
        writableDisk = arguments[index] == "--writable-disk"
        index += 1
        guard index < arguments.count, !arguments[index].hasPrefix("--") else {
            print("Disk option requires an image path.")
            exit(2)
        }
        diskPath = arguments[index]
    case "--floppy", "--floppy2", "--cd", "--second-disk":
        let option = arguments[index]
        index += 1
        guard index < arguments.count, !arguments[index].hasPrefix("--") else {
            print("\(option) requires an image path.")
            exit(2)
        }
        if option == "--floppy" { floppyPaths[0] = arguments[index] }
        else if option == "--floppy2" { floppyPaths[1] = arguments[index] }
        else if option == "--cd" { cdPath = arguments[index] }
        else { secondDiskPath = arguments[index] }
    case "--snapshot":
        index += 1
        guard index < arguments.count else {
            print("--snapshot requires a PNG path.")
            exit(2)
        }
        snapshot = arguments[index]
    default:
        guard !arguments[index].hasPrefix("--") else {
            print("Unknown option: \(arguments[index])")
            exit(2)
        }
        positional.append(arguments[index])
    }
    index += 1
}
guard positional.count <= 2 else {
    print(usage)
    exit(2)
}
// Started with nothing to go on, as a double-click does: open a window.
if arguments.isEmpty { display = true }
// A lone number that names no file is the instruction limit of a run from the remembered ROM.
var romPath = positional.first, limitText = positional.count == 2 ? positional[1] : nil
if positional.count == 1, Int(positional[0]) != nil, !FileManager.default.fileExists(atPath: positional[0]) {
    (romPath, limitText) = (nil, positional[0])
}

if turbo && !display {
    print("--turbo requires --display.")
    exit(2)
}

if noDisk && diskPath != nil {
    print("--no-disk cannot be combined with --disk or --writable-disk.")
    exit(2)
}

/// Which machine and which ROM: what the command line says, else what a window last used,
/// else (in a window) what the user picks.
let setup: MachineSetup = MainActor.assumeIsolated {
    let named = machineName.flatMap(MachineModel.init)
    var rom = romPath.map { URL(fileURLWithPath: $0).absoluteURL }
    var model = named ?? rom.flatMap { MachineModel(rom: $0) }
        ?? (rom == nil && display ? MachineModel.remembered : nil) ?? .classic
    if rom == nil {
        rom = model.rememberedROM
        if let rom { print("ROM: \(rom.path) (last used for the \(model.name))") }
    }
    if rom == nil && display {
        let wanted = named.map { "A \($0.name) ROM image, \($0.romSize / 1024) KiB." }
            ?? "A Macintosh Classic or Classic II ROM image (512 KiB) or a Quadra 700 ROM image (1 MiB): the ROM decides which Macintosh starts."
        guard let chosen = chooseFile("Choose a Macintosh ROM", wanted + " It is remembered for the next time.") else { exit(0) }
        rom = chosen
        if named == nil { model = MachineModel(rom: chosen) ?? model }
    }
    guard let rom else {
        print("No ROM: give a ROM path, or run with --display once and choose one, which is then remembered.")
        exit(2)
    }
    if display {
        let defaults = UserDefaults.standard
        if resolution == nil, let saved = defaults.string(forKey: "Resolution.\(model.rawValue)"), model.resolutions.contains(saved) {
            resolution = saved
        }
        if !arguments.contains("--turbo") { turbo = defaults.bool(forKey: "Turbo.\(model.rawValue)") }
        if !cpuUpgrade { cpuUpgrade = model.cpuUpgrade != nil && defaults.bool(forKey: "CPUUpgrade.\(model.rawValue)") }
        func rememberedPath(_ key: String) -> String? {
            guard let path = defaults.string(forKey: "\(key).\(model.rawValue)"),
                  FileManager.default.fileExists(atPath: path) else { return nil }
            return path
        }
        secondDiskPath = secondDiskPath ?? rememberedPath("SecondDisk")
        cdPath = cdPath ?? rememberedPath("CDImage")
        for drive in floppyPaths.indices {
            floppyPaths[drive] = floppyPaths[drive] ?? rememberedPath("Floppy\(drive)")
        }
    }
    return MachineSetup(model: model, rom: rom, resolution: resolution, maximumColors: maximumColors ?? .millions,
                        cpuUpgrade: cpuUpgrade)
}

guard let limit = Int(limitText ?? (display ? "0" : "100000")),
      limit > 0 || (limit == 0 && (setup.model != .classic || display)) else {
    print("Instruction limit must be positive, or 0 to run without one (in a window, or the Quadra and Classic II headless).")
    exit(2)
}

if maximumColors != nil && (setup.model != .quadra700 || resolution != "1024x768") {
    print("--thousands and --millions require --machine quadra700 --resolution 1024x768.")
    exit(2)
}

if cpuUpgrade && setup.model.cpuUpgrade == nil {
    print("--cpu-upgrade requires --machine quadra700: there is no processor upgrade for the \(setup.model.name).")
    exit(2)
}

/// A window given no startup disk gets the one this machine last had in a window, attached
/// as it was then, unless --no-disk asks for an empty drive. Headless runs do not: a run
/// from the ROM alone is a use of its own, and nothing on its command line asked for an
/// image to be written.
let lastDisk = display && diskPath == nil && !noDisk ? setup.model.rememberedStartupDisk : nil
var startupNotice: (String, String)?
if let lastDisk {
    diskPath = lastDisk.url.path
    writableDisk = lastDisk.writable
    print("Startup disk: \(lastDisk.url.path) (last used for the \(setup.model.name))")
}

/// The remembered startup disk could not be opened: the window opens with the drive empty
/// and says why. A disk named on the command line that cannot be opened ends the launch.
@MainActor func startWithoutRememberedDisk(_ error: Error) {
    guard let lastDisk else { return }
    startupNotice = lastDisk.failure(error)
    print("\(startupNotice!.0): \(error). Starting without a startup disk.")
    diskPath = nil
}

/// Opens the window on `machine`, which was built from `setup`, until the user quits.
@MainActor func runWindow<Machine: EmulatedMachine>(_ machine: Machine, media: MachineDisplay.Media) {
    setup.model.remember(rom: setup.rom)
    if let boot = media.boot { setup.model.remember(startupDisk: StartupDisk(url: boot, writable: writableDisk)) }
    let cap = limit == 0 ? nil : UInt64(limit)
    let window = MachineDisplay(engine: MachineEmulator(machine: machine, limit: cap, turbo: turbo), setup: setup, limit: cap,
                                snapshot: snapshot, media: media)
    window.launchNotice = startupNotice
    window.run()
}

/// Puts the second hard disk, CD-ROM and floppy images named on the command line into
/// `machine` and returns what the window's title should name.
@MainActor func attachMedia<Machine: MediaMachine>(to machine: inout Machine) throws -> MachineDisplay.Media {
    var media = MachineDisplay.Media(boot: diskPath.map { URL(fileURLWithPath: $0) })
    func unavailable(_ error: Error, path: String, option: String) throws {
        // Explicit paths remain errors; only restored preferences are optional.
        guard display && !arguments.contains(option) else { throw error }
        let message = "\(path): \(error.localizedDescription) The drive was left empty."
        print(message)
        if let previous = startupNotice {
            startupNotice = (previous.0, previous.1 + "\n\n" + message)
        } else {
            startupNotice = ("Remembered media could not be opened", message)
        }
    }
    if let secondDiskPath {
        do {
            // Written in place when the file allows it, like a disk attached from the menu.
            let url = URL(fileURLWithPath: secondDiskPath)
            let disk = FileManager.default.isWritableFile(atPath: secondDiskPath) ? try SCSIDisk(writableImageAt: url)
                : try SCSIDisk(image: Array(try Data(contentsOf: url)))
            machine.attachHardDisk(disk, id: 1)
            media.second = url
            print("Attached \(disk.writable ? "WRITABLE" : "read-only") SCSI ID 1: \(secondDiskPath)")
        } catch {
            try unavailable(error, path: secondDiskPath, option: "--second-disk")
        }
    }
    if let cdPath {
        do {
            let url = URL(fileURLWithPath: cdPath)
            machine.apply(.insertCD(try MediaFile(url: url)))
            media.cd = url.lastPathComponent
            print("CD-ROM (SCSI ID \(NCR53C96.cdromID)): \(cdPath)")
        } catch {
            try unavailable(error, path: cdPath, option: "--cd")
        }
    }
    for (drive, path) in floppyPaths.enumerated() {
        guard let path else { continue }
        do {
            guard machine.hasFloppyDrive else {
                throw NSError(domain: "MacClassic", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    "This ROM has no .Sony driver to replace, so there are no floppy drives."])
            }
            let url = URL(fileURLWithPath: path)
            let disk = try FloppyDisk(url: url)
            machine.apply(.insertFloppy(disk, drive: drive))
            media.floppies[drive] = url
            print("Floppy drive \(drive + 1)\(disk.locked ? " (locked)" : ""): \(path)")
        } catch {
            try unavailable(error, path: path, option: drive == 0 ? "--floppy" : "--floppy2")
        }
    }
    return media
}

if setup.model == .quadra700 {
    // Reject unsupported features before opening either the ROM or a disk image.
    guard resolution == nil || resolution == "640x480" || resolution == "1024x768" else {
        print("Quadra --resolution requires 640x480 (default) or 1024x768 (experimental ROM extension).")
        exit(2)
    }
    do {
        var machine = try setup.quadra()
        if resolution == "1024x768" {
            print("Experimental 1024x768: in-memory ROM patch, 4 MB VRAM; black & white, 4, 16, 256 colors and \(maximumColors == .thousands ? "thousands" : "millions"). The other direct-color depth is not advertised. Not a stock Quadra monitor mode.")
        }
        if let diskPath {
            do {
                let url = URL(fileURLWithPath: diskPath)
                let disk = writableDisk ? try SCSIDisk(writableImageAt: url)
                    : try SCSIDisk(image: Array(try Data(contentsOf: url)))
                machine.bus.scsi.attach(disk, id: 0)
                print("Attached \(writableDisk ? "WRITABLE" : "read-only") SCSI ID 0 on the 53C96: \(diskPath)")
            } catch let error where lastDisk != nil {
                startWithoutRememberedDisk(error)
            }
        }
        let media = try attachMedia(to: &machine)
        print("Quadra 700: \(cpuUpgrade ? "Sonnet QuadDoubler (50 MHz MC68040, \(Quadra700.instructionsPerSecond * 2) instructions per emulated second)" : "MC68040"), \(Quadra700Bus.ramSize / 1024 / 1024) MiB RAM, \(Quadra700Bus.romSize) ROM bytes.")
        print("Reset PC=\(hex(machine.cpu.programCounter)) ISP=\(hex(machine.cpu.interruptStackPointer))")
        if display {
            MainActor.assumeIsolated { runWindow(machine, media: media) }
            exit(0)
        }
        var recentPCs: [UInt32] = []
        // Bring-up aids: MACCLASSIC_RAM_DUMP=path writes RAM at exit; MACCLASSIC_WATCH=lo-hi
        // (hex) prints the first few instructions executed in that range and the count.
        let environment = ProcessInfo.processInfo.environment
        let watch = environment["MACCLASSIC_WATCH"].flatMap { text -> ClosedRange<UInt32>? in
            let parts = text.split(separator: "-").compactMap { UInt32($0, radix: 16) }
            return parts.count == 2 ? parts[0]...parts[1] : nil
        }
        var watchHits = 0
        func finishDiagnostics() {
            if let path = environment["MACCLASSIC_RAM_DUMP"] { try? Data(machine.bus.ram).write(to: URL(fileURLWithPath: path)) }
            if watch != nil { print("Watch hits: \(watchHits)") }
        }
        do {
            while limit == 0 || machine.executedInstructions < UInt64(limit) {
                if let watch, watch.contains(machine.cpu.programCounter) {
                    watchHits += 1
                    if watchHits <= 40 { print("WATCH PC=\(hex(machine.cpu.programCounter)) D0=\(hex(machine.cpu[data: 0])) A0=\(hex(machine.cpu[address: 0])) at \(machine.executedInstructions)") }
                }
                recentPCs.append(machine.cpu.programCounter)
                // Trim in batches: removing the oldest entry every instruction shifts the array.
                if recentPCs.count > 4096 { recentPCs.removeFirst(recentPCs.count - 24) }
                let faults = machine.bus.faultCount
                try machine.step()
                if machine.bus.faultCount != faults, environment["MACCLASSIC_FAULT_TRACE"] != nil {
                    print("  fault at instruction \(machine.executedInstructions) after PCs: \(recentPCs.suffix(12).map(hex).joined(separator: " "))")
                    print("  D: " + (0..<8).map { hex(machine.cpu[data: $0]) }.joined(separator: " "))
                    print("  A: " + (0..<8).map { hex(machine.cpu[address: $0]) }.joined(separator: " "))
                }
            }
        } catch {
            print("Execution halted: \(error)")
            print("PC=\(hex(machine.cpu.programCounter)) SR=\(hex(UInt32(machine.cpu.statusRegister))) instructions=\(machine.executedInstructions) overlay=\(machine.bus.overlayEnabled)")
            print("D: " + (0..<8).map { hex(machine.cpu[data: $0]) }.joined(separator: " "))
            print("A: " + (0..<8).map { hex(machine.cpu[address: $0]) }.joined(separator: " "))
            print("VBR=\(hex(machine.cpu.vectorBaseRegister)) Recent PCs: \(recentPCs.suffix(24).map(hex).joined(separator: " "))")
            if let snapshot { try? saveQuadraScreen(machine.bus.video, to: snapshot) }
            finishDiagnostics()
            exit(1)
        }
        print("Instruction limit reached; boot success is not implied.")
        let pc = machine.cpu.programCounter &- 16
        print("Code @\(hex(pc)) (physical): " + (0..<16).map { String(format: "%04X", (try? machine.bus.readWord(at: pc &+ UInt32($0 * 2))) ?? 0) }.joined(separator: " "))
        print("PC=\(hex(machine.cpu.programCounter)) SR=\(hex(UInt32(machine.cpu.statusRegister))) instructions=\(machine.executedInstructions) overlay=\(machine.bus.overlayEnabled)")
        print("D: " + (0..<8).map { hex(machine.cpu[data: $0]) }.joined(separator: " "))
        print("A: " + (0..<8).map { hex(machine.cpu[address: $0]) }.joined(separator: " "))
        print("Recent PCs: \(recentPCs.suffix(24).map(hex).joined(separator: " "))")
        if let snapshot { try saveQuadraScreen(machine.bus.video, to: snapshot) }
        finishDiagnostics()
        exit(0)
    } catch let error as MachineSetup.SetupError {
        print(error.localizedDescription)
        exit(2)
    } catch {
        print("Unable to load Quadra 700: \(error). A 1 MiB Quadra 700 ROM is required; the Classic ROM is not compatible.")
        exit(2)
    }
}

if setup.model == .classicII {
    do {
        var machine = try setup.classicII()
        if let diskPath {
            do {
                let url = URL(fileURLWithPath: diskPath)
                let disk = writableDisk ? try SCSIDisk(writableImageAt: url) : try SCSIDisk(image: Array(try Data(contentsOf: url)))
                machine.bus.scsi.attach(disk, id: 0)
                print("Attached \(writableDisk ? "WRITABLE" : "read-only") SCSI ID 0: \(diskPath)")
            } catch let error where lastDisk != nil {
                startWithoutRememberedDisk(error)
            }
        }
        let media = try attachMedia(to: &machine)
        print("Macintosh Classic II: MC68030 and MC68882, \(ClassicIIBus.ramSize / 1024 / 1024) MiB RAM, \(MacintoshClassicII.instructionsPerSecond) instructions per emulated second.")
        print("Reset PC=\(hex(machine.cpu.programCounter)) ISP=\(hex(machine.cpu.interruptStackPointer))")
        if display {
            MainActor.assumeIsolated { runWindow(machine, media: media) }
            exit(0)
        }
        // Bring-up aid: MACCLASSIC_STOP_ON_ILLEGAL=1 halts at an unassigned opcode instead of
        // giving the guest its illegal instruction or line F exception.
        if ProcessInfo.processInfo.environment["MACCLASSIC_STOP_ON_ILLEGAL"] != nil { machine.cpu.stopsOnIllegalInstruction = true }
        var recentPCs: [UInt32] = []
        var farJumps: [String] = []
        func finish(_ status: Int32) -> Never {
            for line in machine.registerLines { print(line) }
            print("Recent PCs: \(recentPCs.suffix(24).map(hex).joined(separator: " "))")
            if ProcessInfo.processInfo.environment["MACCLASSIC_WATCH"] != nil { print("Far jumps: \(farJumps.suffix(40).joined(separator: " "))") }
            if let snapshot { try? saveClassicIIScreen(machine.bus, to: snapshot) }
            // MACCLASSIC_RAM_DUMP=path writes RAM: the soldered 2 MiB ($800000), then the SIMMs.
            if let path = ProcessInfo.processInfo.environment["MACCLASSIC_RAM_DUMP"] {
                try? Data(machine.bus.ram).write(to: URL(fileURLWithPath: path))
            }
            exit(status)
        }
        // Bring-up aid: MACCLASSIC_WATCH=lo-hi (hex) prints the registers and the program
        // counters that led there, the first time one in that range is reached.
        var watch = ProcessInfo.processInfo.environment["MACCLASSIC_WATCH"].flatMap { text -> ClosedRange<UInt32>? in
            let parts = text.split(separator: "-").compactMap { UInt32($0, radix: 16) }
            return parts.count == 2 ? parts[0]...parts[1] : nil
        }
        do {
            while limit == 0 || machine.executedInstructions < UInt64(limit) {
                if let range = watch, range.contains(machine.cpu.programCounter) {
                    watch = nil
                    print("WATCH at \(machine.executedInstructions):")
                    for line in machine.registerLines { print(line) }
                    print("Before: \(recentPCs.suffix(24).map(hex).joined(separator: " "))")
                    print("Far jumps: \(farJumps.suffix(48).joined(separator: " "))")
                }
                if let last = recentPCs.last, abs(Int(machine.cpu.programCounter) - Int(last)) > 0x400 {
                    farJumps.append("\(hex(last))>\(hex(machine.cpu.programCounter))")
                    if farJumps.count > 4096 { farJumps.removeFirst(farJumps.count - 64) }
                }
                recentPCs.append(machine.cpu.programCounter)
                if recentPCs.count > 4096 { recentPCs.removeFirst(recentPCs.count - 256) }
                try machine.step()
                if machine.isPoweredDown { break }
            }
        } catch {
            print("Execution halted: \(error)")
            finish(1)
        }
        print(machine.isPoweredDown ? "CPU stopped." : "Instruction limit reached; boot success is not implied.")
        finish(0)
    } catch let error as MachineSetup.SetupError {
        print(error.localizedDescription)
        exit(2)
    } catch {
        print("Unable to load the Macintosh Classic II: \(error)")
        exit(2)
    }
}

guard let videoMode = ClassicVideoMode(rawValue: resolution ?? "512x342") else {
    print("Classic --resolution requires 512x342 (default), 800x600 or 1024x768 (experimental monochrome).")
    exit(2)
}
do {
    var machine = try setup.classic()
    if videoMode != .classic {
        print("Experimental \(videoMode.width)×\(videoMode.height) monochrome desktop: ROM patched in memory only; fixed-screen software may be incompatible.")
    }
    if let diskPath {
        do {
            let url = URL(fileURLWithPath: diskPath)
            if writableDisk {
                try machine.bus.scsi.attachWritableDisk(at: url)
                print("Attached WRITABLE SCSI ID 0: \(diskPath). Completed writes are saved immediately; use a working copy.")
            } else {
                let image = Array(try Data(contentsOf: url))
                try machine.bus.scsi.attachDisk(image)
                print("Attached read-only SCSI ID 0: \(diskPath) (\(image.count) bytes)")
            }
        } catch let error where lastDisk != nil {
            startWithoutRememberedDisk(error)
        }
    }
    let media = try attachMedia(to: &machine)
    print("Reset PC=\(hex(machine.cpu.programCounter)) SSP=\(hex(machine.cpu.supervisorStackPointer)) ROM=\(MacintoshBus.romSize) bytes")
    if display {
        MainActor.assumeIsolated { runWindow(machine, media: media) }
        exit(0)
    }
    var recentPCs: [UInt32] = []
    do {
        for _ in 0..<limit {
            recentPCs.append(machine.cpu.programCounter)
            if recentPCs.count > 16 { recentPCs.removeFirst() }
            try machine.step()
            // Only a level-7 interrupt could end STOP with the mask at 7, and nothing raises one.
            if machine.cpu.isStopped, machine.cpu.statusRegister & 0x0700 == 0x0700 { break }
        }
        print(machine.cpu.isStopped ? "CPU stopped." : "Instruction limit reached; boot success is not implied.")
        report(machine)
    } catch {
        print("Execution halted: \(error)")
        print("Recent PCs: \(recentPCs.map(hex).joined(separator: " "))")
        report(machine)
        if let snapshot { try saveClassicScreen(machine.bus, to: snapshot) }
        exit(1)
    }
    if let snapshot { try saveClassicScreen(machine.bus, to: snapshot) }
} catch let error as MachineSetup.SetupError {
    print(error.localizedDescription)
    exit(2)
} catch {
    print("Unable to load machine or save framebuffer: \(error)")
    exit(2)
}
