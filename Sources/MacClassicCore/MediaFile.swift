import Foundation
import Darwin

/// A disk image file, or a raw device such as an optical disc, read and written in place.
/// Unlike `SCSIDisk`, nothing is loaded into memory, so a 650 MB disc costs nothing to
/// insert. Shared by every copy of the drive that holds it.
public final class MediaFile: @unchecked Sendable, Equatable {
    public enum MediaError: Error, Equatable, LocalizedError {
        case cannotOpen(String, Int32), empty, inUse, readFailed(Int32), writeFailed(Int32), closed, readOnly

        public var errorDescription: String? {
            switch self {
            case .cannotOpen(let path, let code): return "\(path) could not be opened: \(String(cString: strerror(code)))."
            case .empty: return "The image is empty."
            case .inUse: return "The image is in use by another program."
            case .readFailed(let code): return "Reading failed: \(String(cString: strerror(code)))."
            case .writeFailed(let code): return "Writing failed: \(String(cString: strerror(code)))."
            case .closed: return "The image has been closed."
            case .readOnly: return "The image is read-only."
            }
        }
    }

    public let url: URL
    /// Bytes available from `base`.
    public let size: Int
    public let writable: Bool
    /// Where the media's first byte lies in the file (after a container header).
    public let base: Int
    private let lock = NSLock()
    private var descriptor: Int32
    /// 1 for a regular file; a raw device must be read in whole blocks of this size.
    private let granularity: Int
    /// The block size of a raw device (2048 for a data CD); nil for a regular file.
    public var deviceBlockSize: Int? { granularity == 1 ? nil : granularity }

    public static func == (lhs: MediaFile, rhs: MediaFile) -> Bool { lhs === rhs }

    /// Opens `url` for reading, and for writing when `writable` and the file allows it
    /// (check `writable` afterwards). A file opened for writing is locked against other
    /// users, as hard disk images are. `base` and `length` select the part that is media.
    public init(url: URL, writable: Bool = false, base: Int = 0, length: Int? = nil) throws {
        self.url = url
        var opened: Int32 = -1
        var canWrite = false
        if writable {
            opened = open(url.path, O_RDWR)
            canWrite = opened >= 0
        }
        if opened < 0 { opened = open(url.path, O_RDONLY) }
        guard opened >= 0 else { throw MediaError.cannotOpen(url.path, errno) }
        var info = stat()
        fstat(opened, &info)
        var total = Int(info.st_size)
        var blockSize = 1
        if info.st_mode & S_IFMT == S_IFCHR || info.st_mode & S_IFMT == S_IFBLK {
            // DKIOCGETBLOCKSIZE and DKIOCGETBLOCKCOUNT from <sys/disk.h>.
            var deviceBlock: UInt32 = 0, count: UInt64 = 0
            guard ioctl(opened, 0x4004_6418, &deviceBlock) == 0, ioctl(opened, 0x4008_6419, &count) == 0, deviceBlock > 0 else {
                let code = errno
                Darwin.close(opened)
                throw MediaError.cannotOpen(url.path, code)
            }
            blockSize = Int(deviceBlock)
            total = Int(count) * blockSize
            canWrite = false
        } else if canWrite, flock(opened, LOCK_EX | LOCK_NB) != 0 {
            Darwin.close(opened)
            throw MediaError.inUse
        }
        let available = max(0, total - base)
        let used = min(length ?? available, available)
        guard used > 0 else {
            Darwin.close(opened)
            throw MediaError.empty
        }
        descriptor = opened
        granularity = blockSize
        self.base = base
        size = used
        self.writable = canWrite
    }

    deinit { if descriptor >= 0 { Darwin.close(descriptor) } }

    public var isClosed: Bool { lock.withLock { descriptor < 0 } }

    public func close() {
        lock.withLock {
            guard descriptor >= 0 else { return }
            if writable { fsync(descriptor) }
            Darwin.close(descriptor)
            descriptor = -1
        }
    }

    /// `count` bytes from `offset`; anything past the end reads as zero.
    public func read(at offset: Int, count: Int) throws -> [UInt8] {
        var result = [UInt8](repeating: 0, count: count)
        let wanted = max(0, min(count, size - offset))
        guard wanted > 0 else { return result }
        try lock.withLock {
            guard descriptor >= 0 else { throw MediaError.closed }
            let start = base + offset
            if granularity == 1 {
                try result.withUnsafeMutableBytes { buffer in
                    var done = 0
                    while done < wanted {
                        let got = pread(descriptor, buffer.baseAddress! + done, wanted - done, off_t(start + done))
                        if got < 0 { throw MediaError.readFailed(errno) }
                        if got == 0 { break }
                        done += got
                    }
                }
            } else {
                // A raw device transfers whole blocks into aligned memory.
                let first = start / granularity * granularity
                let span = (start + wanted + granularity - 1) / granularity * granularity - first
                let aligned = UnsafeMutableRawPointer.allocate(byteCount: span, alignment: 4096)
                defer { aligned.deallocate() }
                var done = 0
                while done < span {
                    let got = pread(descriptor, aligned + done, span - done, off_t(first + done))
                    if got < 0 { throw MediaError.readFailed(errno) }
                    if got == 0 { break }
                    done += got
                }
                let usable = max(0, min(wanted, done - (start - first)))
                result.withUnsafeMutableBytes { $0.baseAddress!.copyMemory(from: aligned + (start - first), byteCount: usable) }
            }
        }
        return result
    }

    /// Writes within the media; bytes past its end are dropped.
    public func write(_ bytes: [UInt8], at offset: Int) throws {
        guard writable else { throw MediaError.readOnly }
        let wanted = max(0, min(bytes.count, size - offset))
        guard wanted > 0 else { return }
        try lock.withLock {
            guard descriptor >= 0 else { throw MediaError.closed }
            try bytes.withUnsafeBytes { buffer in
                var done = 0
                while done < wanted {
                    let put = pwrite(descriptor, buffer.baseAddress! + done, wanted - done, off_t(base + offset + done))
                    if put <= 0 { throw MediaError.writeFailed(errno) }
                    done += put
                }
            }
        }
    }

    /// Writes outside the media area (a container header).
    func writeContainer(_ bytes: [UInt8], at offset: Int) throws {
        guard writable else { throw MediaError.readOnly }
        try lock.withLock {
            guard descriptor >= 0 else { throw MediaError.closed }
            let put = bytes.withUnsafeBytes { pwrite(descriptor, $0.baseAddress!, bytes.count, off_t(offset)) }
            if put != bytes.count { throw MediaError.writeFailed(errno) }
        }
    }

    func readContainer(at offset: Int, count: Int) throws -> [UInt8] {
        var result = [UInt8](repeating: 0, count: count)
        try lock.withLock {
            guard descriptor >= 0 else { throw MediaError.closed }
            let got = result.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress!, count, off_t(offset)) }
            if got < 0 { throw MediaError.readFailed(errno) }
        }
        return result
    }

    public func synchronize() {
        lock.withLock { if descriptor >= 0 && writable { fsync(descriptor) } }
    }
}
