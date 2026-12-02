import AppKit
import MacClassicCore

func screenImage(_ bus: MacintoshBus) -> CGImage {
    let data = Data(bus.screenPixels()) as CFData
    let provider = CGDataProvider(data: data)!
    return CGImage(width: bus.displayWidth, height: bus.displayHeight,
                   bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: bus.displayWidth,
                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}

func saveClassicScreen(_ bus: MacintoshBus, to path: String) throws {
    let bitmap = NSBitmapImageRep(cgImage: screenImage(bus))
    try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    print("Saved framebuffer to \(path), base $\(hex(bus.screenBase))")
}

/// Saves the DAFB's visible frame (or reports that video is not yet enabled/programmed).
func saveQuadraScreen(_ video: DAFB, to path: String) throws {
    let frame = video.frame()
    guard frame.width > 0, frame.height > 0 else {
        print("DAFB display not active (enabled=\(video.displayEnabled) \(video.width)x\(video.height) \(video.bitsPerPixel)bpp); no PNG written.")
        return
    }
    var bytes = [UInt8](repeating: 255, count: frame.width * frame.height * 4)
    for (index, pixel) in frame.pixels.enumerated() {
        bytes[index * 4] = UInt8(truncatingIfNeeded: pixel >> 16)
        bytes[index * 4 + 1] = UInt8(truncatingIfNeeded: pixel >> 8)
        bytes[index * 4 + 2] = UInt8(truncatingIfNeeded: pixel)
    }
    let provider = CGDataProvider(data: Data(bytes) as CFData)!
    let image = CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32,
                        bytesPerRow: frame.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    print("Saved DAFB frame \(frame.width)x\(frame.height) \(video.bitsPerPixel)bpp base $\(hex(video.base)) to \(path)")
}
