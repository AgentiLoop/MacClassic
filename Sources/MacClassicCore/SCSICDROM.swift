import Foundation

/// SCSI CD-ROM drive that System 7's Apple CD-ROM driver accepts: it identifies as the
/// Sony CDU-8002 of an AppleCD SC Plus and answers Apple's vendor commands.
/// Identity, the $B0 "no disc" sense code, the Apple mode page and the vendor command set
/// follow MAME src/devices/bus/nscsi/cd.cpp (nscsi_cdrom_apple_device), retrieved
/// December 1, 2026; not verified against a real drive. A disc is one data track: the
/// image is the raw contents of the disc in 2048-byte sectors, whatever file system it
/// holds (HFS, HFS+, ISO 9660). Audio tracks and playback are not modelled. The guest may
/// switch the logical block size to 512 bytes with MODE SELECT, as Apple's driver does to
/// read HFS partitions.
public struct SCSICDROM: Equatable, Sendable {
    public static let sectorSize = 2048

    public private(set) var media: MediaFile?
    /// Logical block size chosen by the guest: 512 or 2048.
    public private(set) var blockSize = SCSICDROM.sectorSize
    private var mediaChanged = false
    private var senseKey: UInt8 = 0
    private var senseCode: UInt8 = 0
    /// The guest has locked the disc in with PREVENT MEDIUM REMOVAL, as it does while a
    /// volume on it is mounted.
    public private(set) var removalPrevented = false
    private var pendingModeSelect = 0
    /// Bytes of an Apple AUDIO CONTROL parameter list still to arrive (volume; ignored).
    private var pendingAudioControl = 0
    public private(set) var commandCount = 0
    public private(set) var bytesRead = 0
    /// How many discs the guest has ejected, for the host to notice.
    public private(set) var guestEjects = 0
    public private(set) var lastCommand: [UInt8] = []

    public init() {}

    public var sectorCount: Int { ((media?.size ?? 0) + Self.sectorSize - 1) / Self.sectorSize }
    private var blockCount: Int { sectorCount * (Self.sectorSize / blockSize) }

    /// Puts a disc in the drive, replacing any that is there. The guest learns of it from
    /// the unit attention its next command receives.
    public mutating func insert(_ disc: MediaFile) {
        media?.close()
        media = disc
        mediaChanged = true
        removalPrevented = false
    }

    /// Takes the disc out from the host side, whether or not the guest still has it mounted.
    public mutating func eject() {
        media?.close()
        media = nil
        mediaChanged = false
        removalPrevented = false
    }

    public mutating func reset() {
        senseKey = 0
        senseCode = 0
        pendingModeSelect = 0
        removalPrevented = false
        blockSize = Self.sectorSize
    }

    public mutating func execute(_ cdb: [UInt8]) -> SCSIDisk.Response {
        pendingModeSelect = 0
        pendingAudioControl = 0
        commandCount += 1
        lastCommand = cdb
        guard let opcode = cdb.first, cdb.count == SCSIDisk.commandLength(opcode) else { return failure(5, 0x24) }
        if opcode == 0x12 { return inquiry(cdb) }
        if opcode == 0x03 {
            var data = [UInt8](repeating: 0, count: 18)
            data[0] = 0x70
            data[2] = senseKey
            data[7] = 10
            data[12] = senseCode
            senseKey = 0
            senseCode = 0
            return .init(data: Array(data.prefix(Int(cdb[4]))))
        }
        if cdb[1] & 0xE0 != 0 { return failure(5, 0x25) }
        // The first other command after a disc change reports it.
        if mediaChanged {
            mediaChanged = false
            return failure(6, 0x28)
        }
        switch opcode {
        case 0x00: // TEST UNIT READY
            return media == nil ? noDisc() : .init()
        case 0x01, 0x0B, 0x2B: // REZERO, SEEK
            return media == nil ? noDisc() : .init()
        case 0x08, 0x28: // READ (6)/(10)
            guard let media else { return noDisc() }
            let lba: Int, count: Int
            if opcode == 0x08 {
                lba = Int(cdb[1] & 31) << 16 | Int(cdb[2]) << 8 | Int(cdb[3])
                count = cdb[4] == 0 ? 256 : Int(cdb[4])
            } else {
                lba = cdb[2...5].reduce(0) { $0 << 8 | Int($1) }
                count = Int(cdb[7]) << 8 | Int(cdb[8])
            }
            guard lba <= blockCount, count <= blockCount - lba else { return failure(5, 0x21) }
            guard count > 0 else { return .init() }
            guard let data = try? media.read(at: lba * blockSize, count: count * blockSize) else { return failure(3, 0x11) }
            bytesRead += data.count
            return .init(data: data)
        case 0x25: // READ CAPACITY
            guard media != nil else { return noDisc() }
            let last = UInt32(max(0, blockCount - 1))
            return .init(data: [UInt8(last >> 24), UInt8(truncatingIfNeeded: last >> 16), UInt8(truncatingIfNeeded: last >> 8),
                                UInt8(truncatingIfNeeded: last), 0, 0, UInt8(blockSize >> 8), UInt8(truncatingIfNeeded: blockSize)])
        case 0x1A: // MODE SENSE (6)
            let page = cdb[2] & 0x3F
            let last = max(0, blockCount - 1)
            var data: [UInt8] = [0, 0, 0x80, 0] // length, medium type, write-protected, descriptor length
            if cdb[1] & 8 == 0 {
                data[3] = 8
                data += [0, UInt8(truncatingIfNeeded: last >> 16), UInt8(truncatingIfNeeded: last >> 8), UInt8(truncatingIfNeeded: last),
                         0, 0, UInt8(blockSize >> 8), UInt8(truncatingIfNeeded: blockSize)]
            }
            switch page {
            case 0x01: data += [0x01, 0x0A, 0x01, 0x01, 0, 0, 0, 0, 0, 0, 0, 0]
            case 0x30, 0x3F: data += [0x30, 0x16] + Array("APPLE COMPUTER, INC   ".utf8) // Apple's vendor page
            case 0x00: break
            default: return failure(5, 0x24)
            }
            data[0] = UInt8(data.count - 1)
            return .init(data: Array(data.prefix(Int(cdb[4]))))
        case 0x15: // MODE SELECT (6): the block descriptor sets the logical block size
            pendingModeSelect = Int(cdb[4])
            return .init(dataOutCount: pendingModeSelect)
        case 0x1B: // START STOP UNIT; LoEj with Start clear ejects
            if cdb[4] & 3 == 2 { return ejectByGuest() }
            return .init()
        case 0x1E: // PREVENT ALLOW MEDIUM REMOVAL
            removalPrevented = cdb[4] & 1 != 0
            return .init()
        case 0xC0: // Apple EJECT DISC
            return ejectByGuest()
        case 0xC1: // Apple READ TOC: one data track starting at 00:02:00
            guard media != nil else { return noDisc() }
            let size = Int(cdb[7]) << 8 | Int(cdb[8])
            switch cdb[9] & 0xC0 {
            case 0x00: return .init(data: Array([0x01, 0x01, 0, 0].prefix(max(size, 4))))
            case 0x40: return .init(data: Self.bcdMSF(sectorCount + 150) + [0])
            case 0x80:
                // Every entry asked for; past the last track, the lead-out repeats.
                var data: [UInt8] = []
                for entry in 0..<max(1, size / 4) {
                    data += [0x14] + Self.bcdMSF(entry == 0 && cdb[5] <= 1 ? 150 : sectorCount + 150)
                }
                return .init(data: data)
            default: return failure(5, 0x24)
            }
        case 0x43: // READ TOC, format 0
            guard media != nil else { return noDisc() }
            let msf = cdb[1] & 2 != 0
            func address(_ lba: Int) -> [UInt8] {
                if msf { let f = lba + 150; return [0, UInt8(f / 4500), UInt8(f / 75 % 60), UInt8(f % 75)] }
                return [UInt8(truncatingIfNeeded: lba >> 24), UInt8(truncatingIfNeeded: lba >> 16), UInt8(truncatingIfNeeded: lba >> 8), UInt8(truncatingIfNeeded: lba)]
            }
            var data: [UInt8] = [0, 18, 1, 1]
            if cdb[6] <= 1 { data += [0, 0x14, 1, 0] + address(0) }
            data += [0, 0x14, 0xAA, 0] + address(sectorCount)
            data[1] = UInt8(data.count - 2)
            return .init(data: Array(data.prefix(Int(cdb[7]) << 8 | Int(cdb[8]))))
        case 0xC2: // Apple READ Q SUBCODE: track 1, index 1, at the start
            guard media != nil else { return noDisc() }
            return .init(data: [0x14, 0x01, 0x01, 0, 0, 0, 0, 0x02, 0])
        case 0xCC: // Apple AUDIO STATUS: idle
            guard media != nil else { return noDisc() }
            return .init(data: [5, 0, 0x14, 0, 0x02, 0])
        case 0xCE: // Apple AUDIO CONTROL: output volumes
            guard media != nil else { return noDisc() }
            pendingAudioControl = Int(cdb[8])
            return .init(dataOutCount: pendingAudioControl)
        case 0xC8, 0xC9, 0xCA, 0xCB, 0xCD: // audio search, play, pause, stop, scan: nothing to play
            return media == nil ? noDisc() : .init()
        default:
            return failure(5, 0x20)
        }
    }

    /// The parameter list of MODE SELECT or AUDIO CONTROL.
    public mutating func completeWrite(_ data: [UInt8]) -> SCSIDisk.Response {
        if pendingAudioControl > 0 {
            defer { pendingAudioControl = 0 }
            return data.count == pendingAudioControl ? .init() : failure(5, 0x24)
        }
        let expected = pendingModeSelect
        pendingModeSelect = 0
        guard expected > 0, data.count == expected else { return failure(5, 0x24) }
        if data.count >= 12, data[3] == 8 {
            let size = Int(data[9]) << 16 | Int(data[10]) << 8 | Int(data[11])
            guard size == 512 || size == 2048 else { return failure(5, 0x26) }
            blockSize = size
        }
        return .init()
    }

    private mutating func inquiry(_ cdb: [UInt8]) -> SCSIDisk.Response {
        guard cdb[1] & 1 == 0, cdb[2] == 0 else { return failure(5, 0x24) }
        // Data taken by MAME from the ROM of an AppleCD 150.
        var data = [UInt8](repeating: 0, count: 54)
        data[0] = cdb[1] & 0xE0 == 0 ? 0x05 : 0x7F
        data[1] = 0x80
        data[2] = 0x01
        data[3] = 0x01
        data[4] = 0x31
        data.replaceSubrange(8..<36, with: Array("SONY    CD-ROM CDU-8002 1.8g".utf8))
        data.replaceSubrange(39..<51, with: [0xD0, 0x90, 0x27, 0x3E, 0x01, 0x04, 0x91, 0x00, 0x18, 0x06, 0xF0, 0xFE])
        return .init(data: Array(data.prefix(Int(cdb[4]))))
    }

    private mutating func ejectByGuest() -> SCSIDisk.Response {
        if removalPrevented { return failure(5, 0x53) }
        if media != nil {
            media?.close()
            media = nil
            guestEjects += 1
        }
        mediaChanged = false
        return .init()
    }

    private mutating func noDisc() -> SCSIDisk.Response { failure(2, 0xB0) }

    private mutating func failure(_ key: UInt8, _ code: UInt8) -> SCSIDisk.Response {
        senseKey = key
        senseCode = code
        return .init(status: 2)
    }

    /// Minutes, seconds and frames of an absolute frame number, each in BCD.
    private static func bcdMSF(_ frame: Int) -> [UInt8] {
        func bcd(_ value: Int) -> UInt8 { UInt8(value / 10 % 10 << 4 | value % 10) }
        return [bcd(frame / 4500), bcd(frame / 75 % 60), bcd(frame % 75)]
    }
}
