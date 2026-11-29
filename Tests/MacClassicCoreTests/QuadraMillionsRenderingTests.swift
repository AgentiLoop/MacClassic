import Testing
import Foundation
import CoreGraphics
@testable import MacClassicCore

@Test func quadraMillionsCGImageMatchesRGBADecoder() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    bus.video.monitor = .rgb1024x768
    try bus.writeLong(1024, at: 0xF980_0008)
    try bus.writeLong(0xDC, at: 0xF980_0220)
    try bus.writeLong(0, at: 0xF980_0140)
    try bus.writeLong(1024, at: 0xF980_0144)
    try bus.writeLong(0, at: 0xF980_015C)
    try bus.writeLong(1536, at: 0xF980_0160)
    try bus.writeLong(0, at: 0xF980_0100)
    // Vary the unused high byte too: it must not become alpha in the host image.
    for y in 0..<768 {
        for x in 0..<1024 {
            let value = UInt32(truncatingIfNeeded: x &* 0x0103070B ^ y &* 0x070B0D11)
            try bus.writeLong(value, at: DAFB.vramBase + UInt32(y * 4096 + x * 4))
        }
    }
    let video = bus.video
    #expect(video.bitsPerPixel == 32 && video.rowBytes == 4096)
    var rgba: [UInt8] = []
    _ = video.renderRGBA(into: &rgba)
    let direct = Data(video.vram.prefix(768 * 4096))
    func image(_ bytes: Data, _ alpha: CGImageAlphaInfo) throws -> CGImage {
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        return try #require(CGImage(width: 1024, height: 768, bitsPerComponent: 8,
            bitsPerPixel: 32, bytesPerRow: 4096, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }
    func raster(_ image: CGImage) throws -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: 1024 * 768 * 4)
        try pixels.withUnsafeMutableBytes { storage in
            let context = try #require(CGContext(data: storage.baseAddress, width: 1024,
                height: 768, bitsPerComponent: 8, bytesPerRow: 4096,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1024, height: 768))
        }
        return pixels
    }
    let directPixels = try raster(image(direct, .noneSkipFirst))
    let decodedPixels = try raster(image(Data(rgba), .noneSkipLast))
    let differences = zip(directPixels, decodedPixels).filter { $0 != $1 }.count
    #expect(differences == 0)
    print("Millions CGImage comparison: \(differences) differing bytes across 1024x768 pixels")
}
