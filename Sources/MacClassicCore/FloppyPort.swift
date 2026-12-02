import Foundation

/// A floppy disk image: raw sectors, or the same inside an Apple Disk Copy 4.2 container.
public final class FloppyDisk: @unchecked Sendable, Equatable {
    public enum ImageError: Error, Equatable, LocalizedError {
        case notADisk(Int)

        public var errorDescription: String? {
            switch self {
            case .notADisk(let size): return "A floppy disk image is a whole number of 512-byte sectors; this file has \(size) bytes."
            }
        }
    }

    public let media: MediaFile
    public let isDiskCopy: Bool
    /// Set by any write, so that a Disk Copy checksum is only rewritten when needed.
    private var modified = false
    public var url: URL { media.url }
    public var blockCount: Int { media.size / 512 }
    public var locked: Bool { !media.writable }

    public static func == (lhs: FloppyDisk, rhs: FloppyDisk) -> Bool { lhs === rhs }

    /// Opens an image for writing where the file allows it, otherwise locked.
    public init(url: URL, writable: Bool = true) throws {
        let whole = try MediaFile(url: url, writable: false)
        // Disk Copy 4.2: name, data size at $40, tag size at $44, $0100 at $52, data from $54.
        let header = try whole.read(at: 0, count: 84)
        let dataSize = header[0x40..<0x44].reduce(0) { $0 << 8 | Int($1) }
        let tagSize = header[0x44..<0x48].reduce(0) { $0 << 8 | Int($1) }
        let diskCopy = header[0] <= 63 && header[0x52] == 0x01 && header[0x53] == 0x00
            && dataSize > 0 && dataSize % 512 == 0 && 84 + dataSize + tagSize == whole.size
        let size = whole.size
        whole.close()
        guard diskCopy || (size > 0 && size % 512 == 0) else { throw ImageError.notADisk(size) }
        isDiskCopy = diskCopy
        media = try MediaFile(url: url, writable: writable, base: diskCopy ? 84 : 0, length: diskCopy ? dataSize : nil)
    }

    func read(block: Int) throws -> [UInt8] { try media.read(at: block * 512, count: 512) }

    func write(_ bytes: [UInt8], block: Int) throws {
        try media.write(bytes, at: block * 512)
        modified = true
    }

    /// Finishes with the image: a Disk Copy container gets the checksum of its new contents.
    public func close() {
        if modified && isDiskCopy, let data = try? media.read(at: 0, count: media.size) {
            var checksum: UInt32 = 0
            for index in stride(from: 0, to: data.count - 1, by: 2) {
                checksum &+= UInt32(data[index]) << 8 | UInt32(data[index + 1])
                checksum = checksum >> 1 | checksum << 31
            }
            try? media.writeContainer((0..<4).map { UInt8(truncatingIfNeeded: checksum >> (24 - $0 * 8)) }, at: 0x48)
        }
        modified = false
        media.close()
    }
}

/// The hardware half of the replacement .Sony driver (`FloppyDriver`): one floppy drive as
/// a block device; the machine has `driveCount` of them, `spacing` bytes apart. Each is
/// a block device, with no SWIM chip, flux or timing behind it. The driver moves a sector
/// at a time through a 512-byte buffer. Not a model of any real hardware.
///
/// Registers are big-endian longs; a write takes effect when its last byte arrives.
///   $00 status (read): bit 0 disk present, bit 1 locked, bit 2 arrived and not yet accepted
///   $04 size of the disk in sectors (read)
///   $08 sector number for the next READ or WRITE (write)
///   $0C command (write), result of the last command as a Mac OS error code (read)
///   $10 data: the next long of the buffer (read and write)
///   $14 'MCFD' (read)
public struct FloppyPort: Equatable, Sendable {
    /// Offset of drive 1 in the Quadra's I/O window: the guest address is $50F38000.
    /// Drive 2 follows at $50F38020.
    public static let offset: UInt32 = 0x3_8000
    public static let spacing: UInt32 = 0x20
    public static let driveCount = 2

    public enum Command: UInt32 {
        /// Fill the buffer from the selected sector, and rewind.
        case read = 1
        /// Store the buffer in the selected sector.
        case write = 2
        /// The guest gives the disk up: the drive is empty afterwards.
        case eject = 3
        /// The guest has seen the disk that arrived.
        case accept = 4
        /// Point the data register at the start of the buffer.
        case rewind = 5
        /// The guest has seen that the disk it held was taken out.
        case release = 7
    }

    public private(set) var disk: FloppyDisk?
    /// The guest's driver has accepted `disk` and not ejected it.
    public private(set) var heldByGuest = false
    /// The host took a disk the guest held; until the guest notices, the drive reads empty.
    private var removalUnseen = false
    private var block: UInt32 = 0
    private var result: Int32 = 0
    private var buffer = [UInt8](repeating: 0, count: 512)
    private var position = 0
    private var shifter: UInt32 = 0
    private var latch: UInt32 = 0
    public private(set) var sectorsRead = 0
    public private(set) var sectorsWritten = 0
    /// How many disks the guest has ejected, for the host to notice.
    public private(set) var guestEjects = 0

    public init() {}

    /// Puts a disk in the drive. Any disk already there is taken out first, as `eject` does.
    public mutating func insert(_ newDisk: FloppyDisk) {
        eject()
        disk = newDisk
    }

    /// Takes the disk out from the host side, whether or not the guest still uses it.
    public mutating func eject() {
        guard let disk else { return }
        disk.close()
        self.disk = nil
        if heldByGuest { removalUnseen = true }
        heldByGuest = false
    }

    /// The machine restarted: its driver has forgotten the disk, which stays in the drive
    /// and arrives again when the driver next looks.
    public mutating func reset() {
        heldByGuest = false
        removalUnseen = false
        position = 0
        result = 0
    }

    private var visible: FloppyDisk? { removalUnseen ? nil : disk }

    private var status: UInt32 {
        guard let disk = visible else { return 0 }
        return 1 | (disk.locked ? 2 : 0) | (heldByGuest ? 0 : 4)
    }

    public mutating func read(_ offset: Int) -> UInt8 {
        if offset & 3 == 0 {
            switch offset {
            case 0x00: latch = status
            case 0x04: latch = UInt32(visible?.blockCount ?? 0)
            case 0x08: latch = block
            case 0x0C: latch = UInt32(bitPattern: result)
            case 0x10:
                latch = position <= 508 ? buffer[position..<(position + 4)].reduce(0) { $0 << 8 | UInt32($1) } : 0
                position = min(position + 4, 512)
            case 0x14: latch = 0x4D43_4644
            default: latch = 0
            }
        }
        return UInt8(truncatingIfNeeded: latch >> UInt32(24 - (offset & 3) * 8))
    }

    public mutating func write(_ value: UInt8, to offset: Int) {
        shifter = shifter << 8 | UInt32(value)
        guard offset & 3 == 3 else { return }
        switch offset & ~3 {
        case 0x08: block = shifter
        case 0x0C: execute(shifter)
        case 0x10:
            if position <= 508 {
                for index in 0..<4 { buffer[position + index] = UInt8(truncatingIfNeeded: shifter >> UInt32(24 - index * 8)) }
                position += 4
            }
        default: break
        }
    }

    private mutating func execute(_ code: UInt32) {
        result = 0
        switch Command(rawValue: code) {
        case .read, .write:
            guard let disk = visible else { result = -65; return }            // offLinErr
            guard Int(block) < disk.blockCount else { result = -50; return }  // paramErr
            do {
                if code == Command.read.rawValue {
                    buffer = try disk.read(block: Int(block))
                    sectorsRead += 1
                } else {
                    guard !disk.locked else { result = -44; return }          // wPrErr
                    try disk.write(buffer, block: Int(block))
                    sectorsWritten += 1
                }
            } catch {
                result = code == Command.read.rawValue ? -19 : -20            // readErr, writErr
            }
            position = 0
        case .eject:
            if let disk = visible {
                disk.close()
                self.disk = nil
                guestEjects += 1
            }
            heldByGuest = false
        case .accept:
            if visible != nil { heldByGuest = true }
        case .rewind:
            position = 0
        case .release:
            removalUnseen = false
        case nil:
            result = -17                                                       // controlErr
        }
    }
}
