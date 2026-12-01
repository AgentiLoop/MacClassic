import Foundation

/// Where the emulator records what the title bar used to show: instruction count, speed and
/// program counter every few seconds, media changes, and the registers when the CPU halts.
/// One text file, ~/Library/Logs/MacClassic/Quadra700.log; a file over 1 MB is moved to
/// Quadra700.old.log when a session starts.
@MainActor
final class StatusLog {
    let url: URL
    private var handle: FileHandle?
    private let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    init(name: String = "Quadra700") {
        let directory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/MacClassic", isDirectory: true)
        url = directory.appendingPathComponent("\(name).log")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size > 1_000_000 {
            let old = directory.appendingPathComponent("\(name).old.log")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
        }
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    func write(_ line: String) {
        guard let data = "\(stamp.string(from: Date()))  \(line)\n".data(using: .utf8) else { return }
        try? handle?.write(contentsOf: data)
    }
}
