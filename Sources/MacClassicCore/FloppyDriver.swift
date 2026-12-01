/// Puts the replacement .Sony driver (`code`, built from Tools/FloppyDriver.c) into a
/// Macintosh ROM in place of the one that drives a SWIM chip, so that floppy images work
/// through `FloppyPort` with no floppy controller emulation behind them.
enum FloppyDriver {
    /// Where a ROM resource's data lies and how much room its block has.
    struct Resource: Equatable {
        var data: Int
        var capacity: Int
    }

    /// Finds a resource in the ROM's resource list. The list hangs off the long at $1A:
    /// a header (offset of the first entry, combo field size) and entries of a combo
    /// field, next and data offsets, type, ID, attributes and name. Twelve bytes of block
    /// header precede the data, with the block's size in the middle long. Layout as read
    /// from the Quadra 700 ROM (checksum $420DBFF3); nil for anything that does not parse.
    static func resource(type: String, named name: String, in rom: [UInt8]) -> Resource? {
        func long(_ at: Int) -> Int? {
            guard at >= 0, at + 4 <= rom.count else { return nil }
            return Int(rom[at]) << 24 | Int(rom[at + 1]) << 16 | Int(rom[at + 2]) << 8 | Int(rom[at + 3])
        }
        guard let header = long(0x1A), header > 0, var entry = long(header), header + 6 <= rom.count else { return nil }
        let combo = Int(rom[header + 5])
        for _ in 0..<1024 where entry > 0 {
            let fields = entry + combo
            guard let next = long(fields), let data = long(fields + 4), fields + 16 <= rom.count else { return nil }
            let nameLength = Int(rom[fields + 15])
            guard fields + 16 + nameLength <= rom.count else { return nil }
            if rom[(fields + 8)..<(fields + 12)].elementsEqual(type.utf8),
               rom[(fields + 16)..<(fields + 16 + nameLength)].elementsEqual(name.utf8) {
                guard let size = long(data - 8), size > 12, data >= 12, data + size - 12 <= rom.count else { return nil }
                return Resource(data: data, capacity: size - 12)
            }
            entry = next
        }
        return nil
    }

    /// Replaces the ROM's .Sony driver, keeping the sum of the ROM's words (its checksum)
    /// by filling the end of the old driver's space. Returns false, leaving `rom` as it
    /// was, when the ROM has no .Sony resource with room for the new driver.
    @discardableResult
    static func install(in rom: inout [UInt8]) -> Bool {
        guard let sony = resource(type: "DRVR", named: ".Sony", in: rom), sony.data % 2 == 0 else { return false }
        let capacity = sony.capacity & ~1
        guard code.count <= capacity else { return false }
        func words(_ bytes: ArraySlice<UInt8>) -> Int {
            stride(from: bytes.startIndex, to: bytes.endIndex - 1, by: 2).reduce(0) { $0 + Int(bytes[$1]) << 8 + Int(bytes[$1 + 1]) }
        }
        var replacement = code + [UInt8](repeating: 0, count: capacity - code.count)
        var missing = words(rom[sony.data..<(sony.data + capacity)]) - words(replacement[...])
        var at = capacity
        while missing > 0 {
            at -= 2
            guard at >= code.count else { return false }
            let word = min(missing, 0xFFFF)
            replacement[at] = UInt8(word >> 8)
            replacement[at + 1] = UInt8(word & 0xFF)
            missing -= word
        }
        guard missing == 0 else { return false }
        rom.replaceSubrange(sony.data..<(sony.data + capacity), with: replacement)
        return true
    }
}
