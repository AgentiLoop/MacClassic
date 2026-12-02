/// Puts the replacement .Sony driver (`code`, built from Tools/FloppyDriver.c) into a
/// Macintosh ROM in place of the one that drives a SWIM chip, so that floppy images work
/// through `FloppyPort` with no floppy controller emulation behind them.
enum FloppyDriver {
    /// Where a ROM resource's data lies and how much room its block has.
    struct Resource: Equatable {
        var data: Int
        var capacity: Int
    }

    /// Finds a resource in a ROM, in whichever of the two layouts the long at $1A leads to.
    static func resource(type: String, named name: String, in rom: [UInt8]) -> Resource? {
        mappedResource(type: type, named: name, in: rom) ?? listedResource(type: type, named: name, in: rom)
    }

    /// The layout of the 68000 ROMs: four bytes past the offset at $1A lies an ordinary
    /// resource map (type list and name list offsets at +24 and +26; types of code, count
    /// less one and reference list offset; references of ID, name offset, attributes and a
    /// three-byte data offset from the start of the ROM). Each resource's data follows an
    /// eight-byte heap block header whose second to fourth bytes are the block's size.
    /// As read from the Macintosh Classic ROM (checksum $A49F9914).
    static func mappedResource(type: String, named name: String, in rom: [UInt8]) -> Resource? {
        func number(_ at: Int, _ bytes: Int) -> Int? {
            guard at >= 0, at + bytes <= rom.count else { return nil }
            return rom[at..<(at + bytes)].reduce(0) { $0 << 8 | Int($1) }
        }
        guard let base = number(0x1A, 4), base > 0, let typeOffset = number(base + 4 + 24, 2), typeOffset == 28,
              let nameOffset = number(base + 4 + 26, 2), let last = number(base + 4 + typeOffset, 2), last < 256 else { return nil }
        let types = base + 4 + typeOffset, names = base + 4 + nameOffset
        for index in 0...last {
            let entry = types + 2 + index * 8
            guard let count = number(entry + 4, 2), let references = number(entry + 6, 2), entry + 4 <= rom.count else { return nil }
            guard rom[entry..<(entry + 4)].elementsEqual(type.utf8) else { continue }
            for reference in 0...count {
                let at = types + references + reference * 12
                guard let nameAt = number(at + 2, 2), let data = number(at + 5, 3) else { return nil }
                guard nameAt != 0xFFFF, let length = number(names + nameAt, 1), names + nameAt + 1 + length <= rom.count,
                      rom[(names + nameAt + 1)..<(names + nameAt + 1 + length)].elementsEqual(name.utf8) else { continue }
                // Block size less its header and the size correction in the tag byte.
                guard data >= 8, let size = number(data - 7, 3), let tag = number(data - 8, 1),
                      case let capacity = size - 8 - (tag & 0x0F), capacity > 0, data + capacity <= rom.count else { return nil }
                return Resource(data: data, capacity: capacity)
            }
        }
        return nil
    }

    /// The layout of the later ROMs: the long at $1A leads to a list with
    /// a header (offset of the first entry, combo field size) and entries of a combo
    /// field, next and data offsets, type, ID, attributes and name. Twelve bytes of block
    /// header precede the data, with the block's size in the middle long. Layout as read
    /// from the Quadra 700 ROM (checksum $420DBFF3); nil for anything that does not parse.
    static func listedResource(type: String, named name: String, in rom: [UInt8]) -> Resource? {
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
