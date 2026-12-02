import AppKit
import MacClassicCore

/// The Macintoshes this emulator can be. A ROM file's size tells which one it is for,
/// and between the two with 512 KiB ROMs the checksum in its first four bytes.
enum MachineModel: String, CaseIterable {
    case classic, classicII = "classic2", quadra700

    /// The Classic II ROM's checksum.
    static let classicIIChecksum: [UInt8] = [0x31, 0x93, 0x67, 0x0E]

    var name: String {
        switch self {
        case .classic: return MacintoshClassic.displayName
        case .classicII: return MacintoshClassicII.displayName
        case .quadra700: return Quadra700.displayName
        }
    }
    var romSize: Int { self == .quadra700 ? Quadra700Bus.romSize : MacintoshBus.romSize }
    /// Screen sizes, the machine's own first.
    var resolutions: [String] {
        switch self {
        case .classic: return ["512x342", "800x600", "1024x768"]
        case .classicII: return ["512x342"]
        case .quadra700: return ["640x480", "1024x768"]
        }
    }

    /// The machine a ROM file is for, by its size and, at 512 KiB, its checksum.
    init?(rom url: URL) {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let head = (try? FileHandle(forReadingFrom: url).read(upToCount: 4)).flatMap { $0 }.map { Array($0) } ?? []
        self.init(romSize: size, head: head)
    }

    init?(romSize: Int, head: [UInt8]) {
        if romSize == MacintoshBus.romSize && head == Self.classicIIChecksum { self = .classicII } else { self.init(romSize: romSize) }
    }
    /// The processor upgrade this machine can be fitted with: its name in the Machine menu
    /// and in the window's title.
    var cpuUpgrade: (name: String, short: String)? {
        self == .quadra700 ? ("Sonnet QuadDoubler (50 MHz 68040)", "QuadDoubler") : nil
    }

    init?(romSize: Int) {
        guard let model = Self.allCases.first(where: { $0.romSize == romSize }) else { return nil }
        self = model
    }

    /// The machine used last in a window.
    static var remembered: MachineModel? { UserDefaults.standard.string(forKey: "Machine").flatMap(MachineModel.init) }

    /// The ROM this machine last ran from in a window, if the file is still there.
    var rememberedROM: URL? {
        guard let path = UserDefaults.standard.string(forKey: "ROM.\(rawValue)"),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// Makes this machine and `rom` what a launch without a ROM path starts.
    func remember(rom: URL) {
        let defaults = UserDefaults.standard
        defaults.set(rawValue, forKey: "Machine")
        defaults.set(rom.path, forKey: "ROM.\(rawValue)")
        var recent = defaults.stringArray(forKey: "RecentROMs") ?? []
        recent.removeAll { $0 == rom.path }
        recent.insert(rom.path, at: 0)
        defaults.set(Array(recent.prefix(8)), forKey: "RecentROMs")
    }

    /// The startup hard disk this machine last had in a window, if the file is still there.
    var rememberedStartupDisk: StartupDisk? {
        guard let path = UserDefaults.standard.string(forKey: "StartupDisk.\(rawValue)"),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return StartupDisk(url: URL(fileURLWithPath: path), writable: UserDefaults.standard.bool(forKey: "StartupDiskWritable.\(rawValue)"))
    }

    /// Makes `disk` what a window of this machine starts up from when it is given no other.
    func remember(startupDisk disk: StartupDisk) {
        UserDefaults.standard.set(disk.url.path, forKey: "StartupDisk.\(rawValue)")
        UserDefaults.standard.set(disk.writable, forKey: "StartupDiskWritable.\(rawValue)")
    }
}

/// A startup hard disk image and how it is attached: written in place, or read-only from
/// memory. A disk that was attached read-only is not written the next time either.
struct StartupDisk {
    var url: URL
    var writable: Bool

    func open() throws -> SCSIDisk {
        writable ? try SCSIDisk(writableImageAt: url) : try SCSIDisk(image: Array(try Data(contentsOf: url)))
    }

    /// An alert's title and text when the image cannot be opened and the Macintosh starts without it.
    func failure(_ error: Error) -> (String, String) {
        let reason = error as? SCSIDisk.ImageError == .imageInUse ? "It is open in another emulator or tool." : "\(error)."
        return ("The startup disk \(url.lastPathComponent) could not be opened",
                "\(reason) The Macintosh has no startup disk: choose one with Machine > Startup Hard Disk… or Machine > Recent Hard Disks.")
    }
}

/// What is fixed when a Macintosh is switched on: which machine it is, its ROM, its
/// screen and its processor. Changing any of them means building the machine again.
struct MachineSetup {
    var model: MachineModel
    var rom: URL
    /// Nil is the machine's own screen size.
    var resolution: String?
    var maximumColors = Quadra700.MaximumColors.millions
    /// The model's `cpuUpgrade` is fitted.
    var cpuUpgrade = false

    enum SetupError: LocalizedError {
        case notAROM(URL, size: Int, MachineModel)
        case invalidChecksum(URL)
        case screenNeedsOtherROM(URL, String, MachineModel)

        var errorDescription: String? {
            switch self {
            case .invalidChecksum(let url):
                return "\(url.lastPathComponent) failed its ROM checksum. Choose an unmodified ROM dump."
            case .notAROM(let url, let size, let model):
                if size == model.romSize {
                    return "\(url.lastPathComponent) is not a \(model.name) ROM: it is a \((MachineModel(rom: url) ?? model).name) ROM."
                }
                let other = MachineModel(rom: url).map { " It has the size of a \($0.name) ROM." } ?? ""
                return "\(url.lastPathComponent) is not a \(model.name) ROM: it holds \(size) bytes, and a \(model.name) ROM holds \(model.romSize).\(other)"
            case .screenNeedsOtherROM(_, let resolution, .classicII):
                return "The Macintosh Classic II has no \(resolution) screen: it runs at 512x342 only."
            case .screenNeedsOtherROM(let url, let resolution, let model):
                return "\(url.lastPathComponent) cannot be used at \(resolution). That screen size is a patch for one ROM, \(model == .classic ? "A49F9914" : "420DBFF3"); other ROMs run at \(model.resolutions[0]) only."
            }
        }
    }

    /// The file name and the checksum the ROM carries in its first four bytes.
    var romDescription: String {
        let head = (try? FileHandle(forReadingFrom: rom).read(upToCount: 4)) ?? Data()
        return rom.lastPathComponent + (head.count == 4 ? "  ($" + head.map { String(format: "%02X", $0) }.joined() + ")" : "")
    }

    private func romBytes() throws -> [UInt8] {
        let bytes = Array(try Data(contentsOf: rom))
        guard bytes.count == model.romSize, MachineModel(romSize: bytes.count, head: Array(bytes.prefix(4))) == model else {
            throw SetupError.notAROM(rom, size: bytes.count, model)
        }
        let stored = bytes.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let checkedSize = model == .classic ? 256 * 1024 : bytes.count
        let checksum = stride(from: 4, to: checkedSize, by: 2).reduce(UInt32(0)) {
            $0 &+ (UInt32(bytes[$1]) << 8 | UInt32(bytes[$1 + 1]))
        }
        guard stored != 0, stored != UInt32.max, checksum == stored else { throw SetupError.invalidChecksum(rom) }
        return bytes
    }

    func classic() throws -> MacintoshClassic {
        let resolution = resolution ?? model.resolutions[0]
        guard let mode = ClassicVideoMode(rawValue: resolution) else { throw SetupError.screenNeedsOtherROM(rom, resolution, model) }
        do {
            return try MacintoshClassic(rom: romBytes(), videoMode: mode)
        } catch ClassicVideoMode.PatchError.unsupportedROM {
            throw SetupError.screenNeedsOtherROM(rom, resolution, model)
        }
    }

    func classicII() throws -> MacintoshClassicII {
        guard resolution == nil || resolution == model.resolutions[0] else {
            throw SetupError.screenNeedsOtherROM(rom, resolution ?? "", model)
        }
        return try MacintoshClassicII(rom: romBytes())
    }

    func quadra() throws -> Quadra700 {
        do {
            return try Quadra700(rom: romBytes(), monitor: resolution == "1024x768" ? .rgb1024x768 : .hiRes640x480,
                                 maximumColors: maximumColors, processor: cpuUpgrade ? .quadDoubler : .mc68040)
        } catch Quadra700BusError.unsupportedVideoROM {
            throw SetupError.screenNeedsOtherROM(rom, resolution ?? model.resolutions[0], model)
        }
    }

    /// A machine built from this setup, with no disks, ready for a window to run.
    func engine(limit: UInt64?, turbo: Bool) throws -> any MachineEngine {
        switch model {
        case .classic: return MachineEmulator(machine: try classic(), limit: limit, turbo: turbo)
        case .classicII: return MachineEmulator(machine: try classicII(), limit: limit, turbo: turbo)
        case .quadra700: return MachineEmulator(machine: try quadra(), limit: limit, turbo: turbo)
        }
    }
}

/// Asks for one file. Works before the application's own event loop runs, for a launch
/// that has no ROM to start from.
@MainActor func chooseFile(_ title: String, _ message: String) -> URL? {
    let app = NSApplication.shared
    if app.activationPolicy() != .regular {
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)
    }
    let panel = NSOpenPanel()
    panel.title = title
    panel.message = message
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    return panel.runModal() == .OK ? panel.url : nil
}
