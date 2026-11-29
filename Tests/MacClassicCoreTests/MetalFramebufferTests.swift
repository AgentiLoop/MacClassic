import Testing
import Metal
@testable import MacClassicCore

@MainActor
private func render(_ frame: PackedFramebuffer, using renderer: MetalFramebufferRenderer,
                    width: Int? = nil, height: Int? = nil) throws -> [UInt8] {
    let width = width ?? max(1, frame.width), height = height ?? max(1, frame.height)
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
        width: width, height: height, mipmapped: false)
    descriptor.usage = [.renderTarget]
    descriptor.storageMode = .shared
    let texture = try #require(renderer.device.makeTexture(descriptor: descriptor))
    let command = try #require(renderer.queue.makeCommandBuffer())
    #expect(renderer.encode(frame, into: texture, command: command))
    command.commit()
    command.waitUntilCompleted()
    #expect(command.status == .completed)
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    bytes.withUnsafeMutableBytes {
        texture.getBytes($0.baseAddress!, bytesPerRow: width * 4,
                         from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
    }
    return bytes
}

private func programmedVideo(bits: Int, width: Int = 37, height: Int = 19,
                             base: Int = 32) -> DAFB {
    var video = DAFB()
    func write(_ offset: Int, _ value: Int) {
        for i in 0..<4 { video.write(UInt8(truncatingIfNeeded: value >> (24 - i * 8)), to: offset + i) }
    }
    if bits == 16 { video.monitor = .rgb1024x768 }
    write(0x000, base >> 9)
    write(0x004, base >> 5 & 15)
    write(0x008, ((width * bits + 7) / 8 + 7) / 4)
    write(0x140, 0)
    write(0x144, width)
    write(0x15C, 0)
    write(0x160, height * 2)
    write(0x200, 0)
    for i in 0..<256 {
        write(0x210, (i * 37) & 255)
        write(0x210, (i * 71) & 255)
        write(0x210, (255 - i))
    }
    write(0x200, 0)
    write(0x220, [1: 0, 2: 8, 4: 16, 8: 24, 16: 0x1E, 32: 28][bits]!)
    write(0x100, 0)
    for i in 0..<min(video.vramCapacity, base + video.rowBytes * video.height + 32) {
        video.writeVRAM(UInt8(truncatingIfNeeded: i * 73 + i / 7), at: i)
    }
    return video
}

@Test @MainActor func metalMatchesDAFBAndModeChanges() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalFramebufferRenderer(device: device)
    for bits in [1, 8, 32, 2, 16, 4, 1] {
        let video = programmedVideo(bits: bits)
        let frame = PackedFramebuffer(video)
        let result = try render(frame, using: renderer)
        var expected: [UInt8] = []
        _ = video.renderRGBA(into: &expected)
        for i in stride(from: 0, to: expected.count, by: 4) { expected.swapAt(i, i + 2) }
        #expect(result == expected, "Metal differs at \(bits)bpp")
    }
    let truncated = programmedVideo(bits: 32, base: DAFB.vramSize - 32)
    let result = try render(PackedFramebuffer(truncated), using: renderer)
    var expected: [UInt8] = []
    _ = truncated.renderRGBA(into: &expected)
    for i in stride(from: 0, to: expected.count, by: 4) { expected.swapAt(i, i + 2) }
    #expect(result == expected)

    // Disabled scanout must clear the previous image, not leave an old desktop visible.
    let black = try render(PackedFramebuffer(DAFB()), using: renderer, width: 37, height: 19)
    #expect(black == Array(repeating: [UInt8(0), 0, 0, 255], count: 37 * 19).flatMap { $0 })
}

@Test @MainActor func metalMonochromeOrientationScalingAndPalette() throws {
    let renderer = try MetalFramebufferRenderer(device: #require(MTLCreateSystemDefaultDevice()))
    var palette = [UInt32](repeating: 0, count: 256)
    palette[0] = 0xFFFFFF
    let frame = PackedFramebuffer(width: 8, height: 2, rowBytes: 1, bitsPerPixel: 1,
                                  bytes: [0x80, 0x01], palette: palette)
    let bytes = try render(frame, using: renderer, width: 16, height: 8)
    for y in 0..<8 {
        for x in 0..<16 {
            let black = y < 2 || y >= 6 || (y < 4 ? x < 2 : x >= 14)
            let offset = (y * 16 + x) * 4
            #expect(Array(bytes[offset..<(offset + 4)]) == [black ? 0 : 255, black ? 0 : 255, black ? 0 : 255, 255])
        }
    }
    palette[1] = 0xFF0000
    let changed = PackedFramebuffer(width: 8, height: 2, rowBytes: 1, bitsPerPixel: 1,
                                    bytes: frame.bytes, palette: palette)
    let red = try render(changed, using: renderer)
    #expect(Array(red.prefix(4)) == [0, 0, 255, 255])
}

@Test @MainActor func metalInFlightUploadsRemainIndependent() throws {
    let renderer = try MetalFramebufferRenderer(device: #require(MTLCreateSystemDefaultDevice()))
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
        width: 8, height: 1, mipmapped: false)
    descriptor.usage = .renderTarget
    descriptor.storageMode = .shared
    var commands: [MTLCommandBuffer] = []
    var textures: [MTLTexture] = []
    for i in 0..<3 {
        let texture = try #require(renderer.device.makeTexture(descriptor: descriptor))
        let command = try #require(renderer.queue.makeCommandBuffer())
        var palette = [UInt32](repeating: 0, count: 256)
        palette[i] = 0x112233 + UInt32(i)
        let frame = PackedFramebuffer(width: 8, height: 1, rowBytes: 8, bitsPerPixel: 8,
                                      bytes: Array(repeating: UInt8(i), count: 8), palette: palette)
        #expect(renderer.encode(frame, into: texture, command: command))
        commands.append(command)
        textures.append(texture)
    }
    let fourth = try #require(renderer.queue.makeCommandBuffer())
    #expect(!renderer.encode(PackedFramebuffer(DAFB()), into: textures[0], command: fourth))
    for command in commands { command.commit() }
    for (i, command) in commands.enumerated() {
        command.waitUntilCompleted()
        #expect(command.status == .completed)
        var bytes = [UInt8](repeating: 0, count: 32)
        bytes.withUnsafeMutableBytes {
            textures[i].getBytes($0.baseAddress!, bytesPerRow: 32, from: MTLRegionMake2D(0, 0, 8, 1), mipmapLevel: 0)
        }
        #expect(bytes == Array(repeating: [UInt8(0x33 + i), 0x22, 0x11, 255], count: 8).flatMap { $0 })
    }
}
