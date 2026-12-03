import Foundation
import Darwin

/// 512-byte-sector SCSI target. Read-only unless explicitly enabled.
public struct SCSIDisk: Equatable, Sendable {
    public enum ImageError: Error, Equatable {
        case invalidSize(Int), notRegularFile, imageInUse, guestVolumeMounted, imageClosed
    }
    public struct Response: Equatable, Sendable {
        public var data: [UInt8] = []
        public var status: UInt8 = 0
        public var dataOutCount: Int = 0
    }

    private var image: [UInt8]
    private var backing: DiskFile?
    private var pendingWrite: Range<Int>?
    private var senseKey: UInt8 = 0
    private var senseCode: UInt8 = 0
    public let writable: Bool
    /// Nominal CPU configuration supplied by the owning machine, not measured throughput.
    public internal(set) var configuredCPUClockHz: UInt32 = 0
    public let desktopTransfer = DesktopTransfer()
    public var blockCount: Int { image.count / 512 }
    public private(set) var commandCount = 0
    public private(set) var bytesRead = 0
    public private(set) var bytesWritten = 0
    public private(set) var lastCommand: [UInt8] = []

    public var isEjected: Bool { backing?.isClosed ?? false }

    /// Checks guest unmount flags, not filesystem integrity. Never set these flags
    /// on the guest's behalf: only its File Manager can flush its cached metadata.
    public var canEject: Bool {
        if isEjected || !writable { return true }
        guard pendingWrite == nil else { return false }
        func word(_ at: Int) -> Int { Int(image[at]) << 8 | Int(image[at + 1]) }
        func long(_ at: Int) -> Int { word(at) << 16 | word(at + 2) }
        func clean(_ start: Int, _ length: Int) -> Bool {
            guard start >= 0, length >= 1536, length <= image.count,
                  start <= image.count - length else { return false }
            let mdb = start + 1024
            // Apple hfs/core/hfs_format.h: unmounted bit 8, inconsistent bits 11/14.
            return word(mdb) == 0x4244 && word(mdb + 124) != 0x482B
                && word(mdb + 10) & 0x4900 == 0x0100
        }
        if image.count >= 1536, word(1024) == 0x4244 { return clean(0, image.count) }
        guard image.count >= 1024, word(0) == 0x4552, word(2) == 512,
              word(512) == 0x504D else { return false }
        let count = long(516)
        guard count > 0, count < image.count / 512 else { return false }
        var volumes = 0
        for entry in 1...count {
            let at = entry * 512
            guard word(at) == 0x504D else { return false }
            let type = image[(at + 48)..<(at + 80)].prefix { $0 != 0 }
            if type.elementsEqual("Apple_HFS".utf8) {
                volumes += 1
                guard clean(long(at + 8) * 512, long(at + 12) * 512) else { return false }
            }
        }
        return volumes > 0
    }

    /// Call on the current disk value after stopping guest execution. All value
    /// copies share this closure. Force does not alter guest filesystem flags.
    public func eject(force: Bool = false) throws {
        guard force || canEject else { throw ImageError.guestVolumeMounted }
        try backing?.close()
    }

    public init(image: [UInt8], writable: Bool = false) throws {
        guard !image.isEmpty, image.count % 512 == 0,
              image.count / 512 <= Int(UInt32.max) else { throw ImageError.invalidSize(image.count) }
        self.image = image
        self.writable = writable
    }

    /// Opens an existing working copy, exclusively locked until all copies of this
    /// target are released. Copies share host-file effects; they are not snapshots.
    public init(writableImageAt url: URL) throws {
        let file = try DiskFile(url: url)
        try self.init(image: file.load(), writable: true)
        backing = file
    }

    public mutating func reset() {
        senseKey = 0
        senseCode = 0
        pendingWrite = nil
    }

    public static func commandLength(_ opcode: UInt8) -> Int {
        // Vendor group 6: the Desktop Import inbox on disks, Apple's commands on the CD-ROM drive.
        if (0xC0...0xCF).contains(opcode) { return 10 }
        switch opcode >> 5 {
        case 0: return 6
        case 1, 2: return 10
        case 4: return 16
        case 5: return 12
        default: return 6
        }
    }

    public mutating func execute(_ cdb: [UInt8]) -> Response {
        guard !isEjected else { return failure(2, 0x3A) }
        pendingWrite = nil
        commandCount += 1
        lastCommand = cdb
        guard let opcode = cdb.first, cdb.count == Self.commandLength(opcode) else {
            return failure(5, 0x24)
        }
        if cdb[1] & 0xE0 != 0 && opcode != 0x12 { return failure(5, 0x25) }
        if (0xC0...0xC2).contains(opcode) {
            guard writable else { return failure(7, 0x27) }
            let response = desktopTransfer.execute(cdb)
            return response.status == 0 ? response : failure(5, 0x24)
        }
        switch opcode {
        case 0xC4: // System Info: configured CPU clock; zero means not supplied.
            guard cdb.dropFirst().allSatisfy({ $0 == 0 }) else { return failure(5, 0x24) }
            let hz = configuredCPUClockHz
            return Response(data: Array("MCPU".utf8) + [UInt8(hz >> 24),
                UInt8(truncatingIfNeeded: hz >> 16), UInt8(truncatingIfNeeded: hz >> 8),
                UInt8(truncatingIfNeeded: hz)])
        case 0xC3: // System Info: read-only host monotonic microseconds, independent of guest speed.
            guard cdb.dropFirst().allSatisfy({ $0 == 0 }) else { return failure(5, 0x24) }
            let micros = UInt32(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds / 1_000)
            return Response(data: Array("MCLK".utf8) + [UInt8(micros >> 24),
                UInt8(truncatingIfNeeded: micros >> 16), UInt8(truncatingIfNeeded: micros >> 8),
                UInt8(truncatingIfNeeded: micros)])
        case 0x00, 0x01, 0x1B, 0x1E: // ready, rezero, start/stop, prevent/allow
            return Response()
        case 0x03: // REQUEST SENSE; clear only after returning the stored sense.
            var data = [UInt8](repeating: 0, count: 18)
            data[0] = 0x70
            data[2] = senseKey
            data[7] = 10
            data[12] = senseCode
            reset()
            return Response(data: Array(data.prefix(Int(cdb[4]))))
        case 0x12: // standard INQUIRY
            guard cdb[1] & 1 == 0, cdb[2] == 0 else { return failure(5, 0x24) }
            var data: [UInt8] = [cdb[1] & 0xE0 == 0 ? 0 : 0x7F, 0, 1, 1, 31, 0, 0, 0]
            data += Array("AGENT   MACCLASSIC DISK  0001".utf8)
            return Response(data: Array(data.prefix(Int(cdb[4]))))
        case 0x25: // READ CAPACITY (10)
            guard cdb[8] & 1 == 0, cdb[2...5].allSatisfy({ $0 == 0 }) else {
                return failure(5, 0x24)
            }
            let last = UInt32(blockCount - 1)
            return Response(data: [UInt8(last >> 24), UInt8(truncatingIfNeeded: last >> 16),
                                   UInt8(truncatingIfNeeded: last >> 8), UInt8(truncatingIfNeeded: last),
                                   0, 0, 2, 0])
        case 0x08, 0x28, 0x0A, 0x2A: // READ/WRITE (6)/(10)
            let writing = opcode == 0x0A || opcode == 0x2A
            if writing && !writable { return failure(7, 0x27) }
            let lba: Int
            let count: Int
            if opcode == 0x08 || opcode == 0x0A {
                lba = Int(cdb[1] & 31) << 16 | Int(cdb[2]) << 8 | Int(cdb[3])
                count = cdb[4] == 0 ? 256 : Int(cdb[4])
            } else {
                lba = cdb[2...5].reduce(0) { $0 << 8 | Int($1) }
                count = Int(cdb[7]) << 8 | Int(cdb[8])
            }
            guard lba <= blockCount, count <= blockCount - lba else { return failure(5, 0x21) }
            let range = (lba * 512)..<((lba + count) * 512)
            if writing {
                if !range.isEmpty { pendingWrite = range }
                return Response(dataOutCount: range.count)
            }
            let data = Array(image[range])
            bytesRead += data.count
            return Response(data: data)
        case 0x1A: // MODE SENSE (6), header and optional block descriptor
            guard cdb[2] & 0x3F == 0 else { return failure(5, 0x24) }
            let protection: UInt8 = writable ? 0 : 0x80
            var data: [UInt8] = [3, 0, protection, 0]
            if cdb[1] & 8 == 0 {
                let count = min(blockCount, 0xFFFFFF)
                data = [11, 0, protection, 8, 0, UInt8(count >> 16),
                        UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count), 0, 0, 2, 0]
            }
            return Response(data: Array(data.prefix(Int(cdb[4]))))
        case 0x04, 0x15: // format and mode select are not implemented
            return writable ? failure(5, 0x20) : failure(7, 0x27)
        default:
            return failure(5, 0x20)
        }
    }

    /// Commit only a complete DATA OUT transfer. Host I/O errors stop the emulator
    /// rather than acknowledging a write that was not saved.
    public mutating func completeWrite(_ data: [UInt8]) throws -> Response {
        let range = pendingWrite
        pendingWrite = nil
        guard let range, data.count == range.count else { return failure(5, 0x24) }
        try backing?.write(data, at: range.lowerBound)
        image.replaceSubrange(range, with: data)
        bytesWritten += data.count
        return Response()
    }

    private mutating func failure(_ key: UInt8, _ code: UInt8) -> Response {
        senseKey = key
        senseCode = code
        return Response(status: 2)
    }
}

/// FileHandle offsets and writes are protected across value copies of a target.
private final class DiskFile: @unchecked Sendable, Equatable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var closed = false

    var isClosed: Bool { lock.withLock { closed } }

    func close() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        try handle.synchronize()
        try handle.close()
        closed = true
    }

    static func == (lhs: DiskFile, rhs: DiskFile) -> Bool { lhs === rhs }

    init(url: URL) throws {
        handle = try FileHandle(forUpdating: url)
        do {
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG else { throw SCSIDisk.ImageError.notRegularFile }
            guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
                throw SCSIDisk.ImageError.imageInUse
            }
        } catch {
            try? handle.close()
            throw error
        }
    }

    deinit { try? handle.close() }

    func load() throws -> [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        try handle.seek(toOffset: 0)
        return Array(try handle.readToEnd() ?? Data())
    }

    func write(_ bytes: [UInt8], at offset: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw SCSIDisk.ImageError.imageClosed }
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: Data(bytes))
        try handle.synchronize()
    }
}
