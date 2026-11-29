import Foundation
import Metal
import Testing
import MacClassicCore

/// Diagnostic timings, not performance thresholds: host scheduling varies between runs.
@Test @MainActor func packedScanoutPreparationTimings() throws {
    let renderer = try MetalFramebufferRenderer(device: #require(MTLCreateSystemDefaultDevice()))
    let bus = try MacintoshBus(rom: Array(repeating: 0xFF, count: MacintoshBus.romSize))
    var checksum = 0
    let iterations = 120
    var start = ProcessInfo.processInfo.systemUptime
    for _ in 0..<iterations { checksum += bus.screenPixels().count }
    let classicCPU = (ProcessInfo.processInfo.systemUptime - start) / Double(iterations)
    start = ProcessInfo.processInfo.systemUptime
    for _ in 0..<iterations { checksum += bus.packedFramebuffer().bytes.count }
    let classicPacked = (ProcessInfo.processInfo.systemUptime - start) / Double(iterations)
    print("Scanout Classic: CPU grayscale \(classicCPU * 1e6) us; packed snapshot \(classicPacked * 1e6) us")

    for bits in [1, 8, 32] {
        var video = DAFB()
        func write(_ offset: Int, _ value: Int) {
            for i in 0..<4 { video.write(UInt8(truncatingIfNeeded: value >> (24 - i * 8)), to: offset + i) }
        }
        write(0x144, 640)
        write(0x160, 960)
        write(0x008, 640 * bits / 8 / 4)
        write(0x220, bits == 1 ? 0 : bits == 8 ? 24 : 28)
        write(0x100, 0)
        var rgba: [UInt8] = []
        start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<iterations { _ = video.renderRGBA(into: &rgba); checksum += rgba.count }
        let cpu = (ProcessInfo.processInfo.systemUptime - start) / Double(iterations)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: 640, height: 480, mipmapped: false)
        descriptor.usage = .renderTarget
        let texture = try #require(renderer.device.makeTexture(descriptor: descriptor))
        var submit = 0.0, gpu = 0.0
        for _ in 0..<iterations {
            start = ProcessInfo.processInfo.systemUptime
            let frame = PackedFramebuffer(video)
            let command = try #require(renderer.queue.makeCommandBuffer())
            #expect(renderer.encode(frame, into: texture, command: command))
            command.commit()
            submit += ProcessInfo.processInfo.systemUptime - start
            command.waitUntilCompleted()
            #expect(command.status == .completed)
            gpu += command.gpuEndTime - command.gpuStartTime
        }
        print("Scanout Quadra 640x480 \(bits)bpp: CPU RGBA \(cpu * 1e6) us; packed+Metal submit \(submit * 1e6 / Double(iterations)) us; GPU \(gpu * 1e6 / Double(iterations)) us")
    }
    #expect(checksum > 0)
}
