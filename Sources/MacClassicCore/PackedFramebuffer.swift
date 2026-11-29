import Foundation

/// One immutable scanout snapshot. Pixels remain in the guest's packed, big-endian format.
public struct PackedFramebuffer: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let rowBytes: Int
    public let bitsPerPixel: Int
    public let bytes: [UInt8]
    public let palette: [UInt32]

    public init(width: Int, height: Int, rowBytes: Int, bitsPerPixel: Int,
                bytes: [UInt8], palette: [UInt32]) {
        precondition(width >= 0 && width <= 2048 && height >= 0 && height <= 2048)
        precondition(rowBytes >= 0 && rowBytes <= 16384)
        precondition([1, 2, 4, 8, 16, 32].contains(bitsPerPixel))
        precondition(palette.count == 256)
        self.width = width
        self.height = height
        self.rowBytes = rowBytes
        self.bitsPerPixel = bitsPerPixel
        self.bytes = bytes
        self.palette = palette
    }

    public init(_ video: DAFB) {
        let width = video.displayEnabled ? min(video.width, 2048) : 0
        let height = video.displayEnabled ? min(video.height, 2048) : 0
        let start = min(Int(video.base), video.vramCapacity)
        let count = width > 0 && height > 0
            ? min((height - 1) * video.rowBytes + (width * video.bitsPerPixel + 7) / 8,
                  video.vramCapacity - start) : 0
        self.init(width: width, height: height, rowBytes: video.rowBytes,
                  bitsPerPixel: video.bitsPerPixel,
                  bytes: Array(video.vram[start..<(start + count)]), palette: video.palette)
    }
}
