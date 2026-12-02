import Foundation

/// Where the emulator records what the title bar used to show: instruction count, speed and
/// program counter every few seconds, media changes, and the registers when the CPU halts.
/// Each session writes a separate file under ~/Library/Logs/MacClassic.
/// The model, process ID and session UUID keep concurrent windows independent.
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
        let session = "\(name)-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"
        url = directory.appendingPathComponent("\(session).log")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
    }

    func write(_ line: String) {
        guard let data = "\(stamp.string(from: Date()))  \(line)\n".data(using: .utf8) else { return }
        try? handle?.write(contentsOf: data)
    }
}
