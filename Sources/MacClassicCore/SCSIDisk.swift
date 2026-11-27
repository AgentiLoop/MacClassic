/// Read-only, 512-byte-sector SCSI direct-access target. No host file writes.
public struct SCSIDisk: Equatable, Sendable {
    public enum ImageError: Error, Equatable { case invalidSize(Int) }
    public struct Response: Equatable, Sendable {
        public var data: [UInt8] = []
        public var status: UInt8 = 0
    }

    private let image: [UInt8]
    private var senseKey: UInt8 = 0
    private var senseCode: UInt8 = 0
    public var blockCount: Int { image.count / 512 }
    public private(set) var commandCount = 0
    public private(set) var bytesRead = 0
    public private(set) var lastCommand: [UInt8] = []

    public init(image: [UInt8]) throws {
        guard !image.isEmpty, image.count % 512 == 0,
              image.count / 512 <= Int(UInt32.max) else { throw ImageError.invalidSize(image.count) }
        self.image = image
    }

    public mutating func reset() {
        senseKey = 0
        senseCode = 0
    }

    public static func commandLength(_ opcode: UInt8) -> Int {
        switch opcode >> 5 {
        case 0: return 6
        case 1, 2: return 10
        case 4: return 16
        case 5: return 12
        default: return 6
        }
    }

    public mutating func execute(_ cdb: [UInt8]) -> Response {
        commandCount += 1
        lastCommand = cdb
        guard let opcode = cdb.first, cdb.count == Self.commandLength(opcode) else {
            return failure(5, 0x24)
        }
        if cdb[1] & 0xE0 != 0 && opcode != 0x12 { return failure(5, 0x25) }
        switch opcode {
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
        case 0x08, 0x28: // READ (6), READ (10)
            let lba: Int
            let count: Int
            if opcode == 0x08 {
                lba = Int(cdb[1] & 31) << 16 | Int(cdb[2]) << 8 | Int(cdb[3])
                count = cdb[4] == 0 ? 256 : Int(cdb[4])
            } else {
                lba = cdb[2...5].reduce(0) { $0 << 8 | Int($1) }
                count = Int(cdb[7]) << 8 | Int(cdb[8])
            }
            guard lba <= blockCount, count <= blockCount - lba else { return failure(5, 0x21) }
            let data = Array(image[(lba * 512)..<((lba + count) * 512)])
            bytesRead += data.count
            return Response(data: data)
        case 0x1A: // MODE SENSE (6), header and optional block descriptor
            guard cdb[2] & 0x3F == 0 else { return failure(5, 0x24) }
            var data: [UInt8] = [3, 0, 0x80, 0] // write protected
            if cdb[1] & 8 == 0 {
                let count = min(blockCount, 0xFFFFFF)
                data = [11, 0, 0x80, 8, 0, UInt8(count >> 16),
                        UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count), 0, 0, 2, 0]
            }
            return Response(data: Array(data.prefix(Int(cdb[4]))))
        case 0x0A, 0x2A, 0x04, 0x15: // writes, format, mode select
            return failure(7, 0x27)
        default:
            return failure(5, 0x20)
        }
    }

    private mutating func failure(_ key: UInt8, _ code: UInt8) -> Response {
        senseKey = key
        senseCode = code
        return Response(status: 2)
    }
}
