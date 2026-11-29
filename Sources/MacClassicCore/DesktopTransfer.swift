import Foundation
import Darwin

/// Copy-only inbox shared by the host UI and a guest importer using vendor SCSI commands.
/// Disk sectors are never changed here; the guest creates files through its File Manager.
public final class DesktopTransfer: @unchecked Sendable, Equatable {
    public enum TransferError: Error, LocalizedError {
        case unavailable, busy, unsupported(String), tooLarge
        public var errorDescription: String? {
            switch self {
            case .unavailable: return "Run Desktop Import inside the emulated Mac before dropping files."
            case .busy: return "A Desktop import is already pending. Wait for it to finish."
            case .unsupported(let path): return "Cannot import \(path). Use regular files and folders with Mac Roman names of at most 31 bytes and paths of at most 254 bytes. Symbolic links are not followed."
            case .tooLarge: return "The drop exceeds the 64 MiB or 4,096-item transfer limit."
            }
        }
    }

    public static func == (lhs: DesktopTransfer, rhs: DesktopTransfer) -> Bool { lhs === rhs }
    private let lock = NSLock()
    private var stream: [UInt8] = []
    private var identifier: UInt32 = 0
    private var itemCount: UInt32 = 0
    private var lastPoll: TimeInterval = -.infinity
    private var message: String?
    private var preparing = false
    public init() {}

    public var ready: Bool {
        lock.withLock { ProcessInfo.processInfo.systemUptime - lastPoll < 5 && stream.isEmpty && !preparing }
    }

    public func takeMessage() -> String? {
        lock.withLock { defer { message = nil }; return message }
    }

    /// Snapshot the drop before publishing it so partial host reads are never visible to the guest.
    public func enqueue(_ urls: [URL]) throws {
        try lock.withLock {
            guard ProcessInfo.processInfo.systemUptime - lastPoll < 5 else { throw TransferError.unavailable }
            guard stream.isEmpty, !preparing else { throw TransferError.busy }
            preparing = true
        }
        defer { lock.withLock { preparing = false } }
        var bytes: [UInt8] = []
        var count: UInt32 = 0
        let manager = FileManager.default
        func append(_ url: URL, path: String) throws {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
            let name = url.lastPathComponent
            guard values.isSymbolicLink != true, values.isRegularFile == true || values.isDirectory == true,
                  !name.contains(":"), let encodedName = name.data(using: .macOSRoman),
                  !encodedName.isEmpty, encodedName.count <= 31,
                  let encodedPath = path.data(using: .macOSRoman), encodedPath.count <= 254 else {
                throw TransferError.unsupported(url.path)
            }
            guard count < 4096 else { throw TransferError.tooLarge }
            let directory = values.isDirectory == true
            var data = Data(), resource = Data(), finder = [UInt8](repeating: 0, count: 8)
            if !directory {
                let resourceURL = URL(fileURLWithPath: url.path + "/..namedfork/rsrc")
                let resourceSize = (try? manager.attributesOfItem(atPath: resourceURL.path)[.size] as? NSNumber)?.intValue ?? 0
                guard (values.fileSize ?? 0) <= 64 * 1024 * 1024 - bytes.count - 280,
                      resourceSize <= 64 * 1024 * 1024 - bytes.count - 280 - (values.fileSize ?? 0) else {
                    throw TransferError.tooLarge
                }
                data = try Data(contentsOf: url)
                if resourceSize > 0 { resource = try Data(contentsOf: resourceURL) }
                var info = [UInt8](repeating: 0, count: 32)
                let result = url.path.withCString { path in
                    info.withUnsafeMutableBytes { getxattr(path, "com.apple.FinderInfo", $0.baseAddress, 32, 0, XATTR_NOFOLLOW) }
                }
                if result == 32 { finder = Array(info.prefix(8)) }
                else if result < 0 && errno != ENOATTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
            guard bytes.count + 280 + data.count + resource.count <= 64 * 1024 * 1024 else { throw TransferError.tooLarge }
            // 280-byte record: kind:u32, dataLength:u32, resourceLength:u32,
            // type/creator:8, reserved:4, Pascal relative path:256, then both forks.
            var header = [UInt8](repeating: 0, count: 280)
            Self.put(directory ? 1 : 0, in: &header, at: 0)
            Self.put(UInt32(data.count), in: &header, at: 4)
            Self.put(UInt32(resource.count), in: &header, at: 8)
            header.replaceSubrange(12..<20, with: finder)
            header[24] = UInt8(encodedPath.count)
            header.replaceSubrange(25..<(25 + encodedPath.count), with: encodedPath)
            bytes += header
            bytes += data
            bytes += resource
            count += 1
            if directory {
                for child in try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    try append(child, path: path + ":" + child.lastPathComponent)
                }
            }
        }
        guard !urls.isEmpty else { throw TransferError.unsupported("empty drop") }
        // Reject ambiguous roots instead of allowing one dropped tree to overwrite another.
        var roots = Set<String>()
        for url in urls {
            guard roots.insert(url.lastPathComponent.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))).inserted else {
                throw TransferError.unsupported("duplicate top-level name: " + url.lastPathComponent)
            }
            try append(url, path: url.lastPathComponent)
        }
        lock.withLock {
            identifier = identifier == .max ? 1 : identifier + 1
            stream = bytes
            itemCount = count
            message = "Queued \(count) item(s); waiting for the guest to finish copying."
        }
    }

    /// C0 polls a 16-byte MCDP/version-1 header; C1 reads an offset/length;
    /// C2 acknowledges an ID with a signed Mac OS error. All CDBs are ten bytes.
    public func execute(_ cdb: [UInt8]) -> SCSIDisk.Response {
        lock.withLock {
            guard cdb.count == 10, cdb[1] == 0, cdb[9] == 0 else { return .init(status: 2) }
            let argument = cdb[2...5].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            switch cdb[0] {
            case 0xC0:
                lastPoll = ProcessInfo.processInfo.systemUptime
                var header = Array("MCDP".utf8) + [UInt8](repeating: 0, count: 12)
                Self.put(1, in: &header, at: 4)
                Self.put(stream.isEmpty ? 0 : identifier, in: &header, at: 8)
                Self.put(itemCount, in: &header, at: 12)
                return .init(data: header)
            case 0xC1:
                let offset = Int(argument), length = Int(cdb[7]) << 8 | Int(cdb[8])
                guard !stream.isEmpty, length > 0, length <= 16384,
                      offset <= stream.count, length <= stream.count - offset else { return .init(status: 2) }
                return .init(data: Array(stream[offset..<(offset + length)]))
            case 0xC2:
                guard !stream.isEmpty, argument == identifier else { return .init(status: 2) }
                let error = Int16(bitPattern: UInt16(cdb[6]) << 8 | UInt16(cdb[7]))
                message = error == 0 ? "Copied \(itemCount) item(s) to the guest Desktop." : "Guest import failed (Mac OS error \(error)). A partial copy may remain on the Desktop."
                stream = []
                itemCount = 0
                return .init()
            default: return .init(status: 2)
            }
        }
    }

    private static func put(_ value: UInt32, in bytes: inout [UInt8], at offset: Int) {
        for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - index * 8)) }
    }
}
