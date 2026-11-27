import CryptoKit
import Foundation

/// The larger desktop is a monochrome ROM extension, not a different raster clock.
public enum ClassicVideoMode: String, Sendable {
    case classic = "512x342"
    case experimental800x600 = "800x600"

    public var width: Int { self == .classic ? 512 : 800 }
    public var height: Int { self == .classic ? 342 : 600 }
    public var bytesPerRow: Int { width / 8 }
    public var byteCount: Int { bytesPerRow * height }

    static let videoBase: UInt32 = 0x540000
    static let setupBase: UInt32 = 0x530000
    // MOVE.L #$540000,$0824.W; RTS. Separate read-only mapping, not stolen ROM space.
    static let setupCode: [UInt8] = [0x21, 0xFC, 0x00, 0x54, 0x00, 0x00, 0x08, 0x24, 0x4E, 0x75]

    public enum PatchError: Error, Equatable {
        case unsupportedROM
    }

    func prepareROM(_ original: [UInt8]) throws -> [UInt8] {
        guard self != .classic else { return original }
        // Check the entire unmodified A49F9914 ROM, not just its checksum header.
        let digest = SHA256.hash(data: Data(original)).map { String(format: "%02x", $0) }.joined()
        guard digest == "c1c47260bacac2473e21849925fbfdf48e5ab584aaef7c6d54569d0cb6b41cce" else {
            throw PatchError.unsupportedROM
        }
        var patched = original
        func word(_ offset: Int, _ value: Int) {
            patched[offset] = UInt8((value >> 8) & 255)
            patched[offset + 1] = UInt8(value & 255)
        }
        func long(_ offset: Int, _ value: Int) {
            word(offset, value >> 16)
            word(offset + 2, value)
        }
        // Classic ROM locations identified by Mini vMac SCRNHACK.h (Classic branch)
        // and ROMEMDEV.c (checksum branch). Only this in-memory copy is patched.
        // https://github.com/minivmac/minivmac/blob/master/src/SCRNHACK.h
        // https://github.com/minivmac/minivmac/blob/master/src/ROMEMDEV.c
        word(0x1C68, 0x6008)
        word(1482, 0x4EB9)
        long(1484, Int(Self.setupBase))
        for offset in [1490, 4272, 4528, 4568, 4586] { word(offset, bytesPerRow) }
        for offset in [1546, 2252, 4264, 102054, 102298, 102324] { word(offset, height) }
        for offset in [1550, 2254, 4268, 102304] { word(offset, width) }
        long(4258, Int(Self.videoBase))
        long(4276, byteCount)
        // Position the startup disk/Mac icon and its question mark/frown.
        for (offset, y, x) in [(3916, -25, -16), (3934, -10, -8),
                                (4490, -25, -16), (4504, -19, -8)] {
            long(offset, Int(Self.videoBase) + (height / 2 + y) * bytesPerRow + (width / 2 + x) / 8)
        }
        word(101890, 0x7000 | bytesPerRow)
        word(102084, 0x7A00 | bytesPerRow)
        word(102010, width - 32)
        word(102016, width - 32)
        word(102048, height - 16)
        return patched
    }
}
