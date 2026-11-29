import Metal

/// Decodes packed guest pixels on the GPU without expanding a CPU-side RGBA image.
@MainActor
public final class MetalFramebufferRenderer {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private final class Slot {
        let available = DispatchSemaphore(value: 1)
        var buffer: MTLBuffer?
    }
    private let slots = [Slot(), Slot(), Slot()]
    private var nextSlot = 0

    public init(device: MTLDevice) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else { throw RendererError.unavailable }
        self.queue = queue
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "scanoutVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "scanoutFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    public enum RendererError: Error { case unavailable }

    /// Returns false instead of blocking the emulation/UI thread if all uploads are busy.
    /// The caller must commit the command buffer after a successful encode.
    public func encode(_ frame: PackedFramebuffer, into target: MTLTexture,
                       command: MTLCommandBuffer) -> Bool {
        let slot = slots[nextSlot]
        guard slot.available.wait(timeout: .now()) == .success else { return false }
        let length = max(1, frame.bytes.count)
        if slot.buffer == nil || slot.buffer!.length < length {
            slot.buffer = device.makeBuffer(length: length, options: .storageModeShared)
        }
        guard let buffer = slot.buffer else { slot.available.signal(); return false }
        frame.bytes.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { buffer.contents().copyMemory(from: base, byteCount: bytes.count) }
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            slot.available.signal()
            return false
        }
        if frame.width > 0 && frame.height > 0 {
            let scale = min(Double(target.width) / Double(frame.width), Double(target.height) / Double(frame.height))
            let width = max(1, (Double(frame.width) * scale).rounded())
            let height = max(1, (Double(frame.height) * scale).rounded())
            encoder.setViewport(MTLViewport(originX: ((Double(target.width) - width) / 2).rounded(.down),
                                            originY: ((Double(target.height) - height) / 2).rounded(.down),
                                            width: width, height: height, znear: 0, zfar: 1))
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentBuffer(buffer, offset: 0, index: 0)
            frame.palette.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
            let parameters = [UInt32(frame.width), UInt32(frame.height), UInt32(frame.rowBytes),
                              UInt32(frame.bitsPerPixel), UInt32(frame.bytes.count)]
            parameters.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2) }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        encoder.endEncoding()
        let available = slot.available
        command.addCompletedHandler { _ in available.signal() }
        nextSlot = (nextSlot + 1) % slots.count
        return true
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 position [[position]]; float2 uv; };
    struct Frame { uint width, height, rowBytes, bits, count; };
    vertex Vertex scanoutVertex(uint i [[vertex_id]]) {
        float2 p = float2(i == 1 ? 3.0 : -1.0, i == 2 ? 3.0 : -1.0);
        return { float4(p, 0, 1), float2((p.x + 1) * 0.5, (1 - p.y) * 0.5) };
    }
    uint loadByte(const device uchar *bytes, uint offset, uint count) {
        return offset < count ? uint(bytes[offset]) : 0;
    }
    fragment float4 scanoutFragment(Vertex in [[stage_in]],
        const device uchar *bytes [[buffer(0)]], constant uint *palette [[buffer(1)]],
        constant Frame &f [[buffer(2)]]) {
        uint2 p = min(uint2(max(in.uv, float2(0)) * float2(f.width, f.height)), uint2(f.width - 1, f.height - 1));
        uint line = p.y * f.rowBytes;
        uint color;
        if (f.bits == 32) {
            uint o = line + p.x * 4;
            color = (loadByte(bytes, o + 1, f.count) << 16) | (loadByte(bytes, o + 2, f.count) << 8) | loadByte(bytes, o + 3, f.count);
        } else if (f.bits == 16) {
            uint o = line + p.x * 2;
            uint v = (loadByte(bytes, o, f.count) << 8) | loadByte(bytes, o + 1, f.count);
            color = ((v >> 10 & 31) << 19) | ((v >> 5 & 31) << 11) | ((v & 31) << 3);
        } else {
            uint bit = p.x * f.bits;
            uint index = (loadByte(bytes, line + bit / 8, f.count) >> (8 - f.bits - bit % 8)) & ((1 << f.bits) - 1);
            color = palette[index];
        }
        return float4(float3((color >> 16) & 255, (color >> 8) & 255, color & 255) / 255.0, 1);
    }
    """
}
