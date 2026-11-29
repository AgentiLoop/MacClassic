import AppKit
import MetalKit
import MacClassicCore

/// Input stays on the enclosing guest view; MetalKit only manages its drawable.
@MainActor
private final class ScanoutCanvas: MTKView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
class MetalScreenView: NSView, MTKViewDelegate {
    private var renderer: MetalFramebufferRenderer?
    private var canvas: ScanoutCanvas?
    private var snapshot: PackedFramebuffer?
    private var fallbackImage: CGImage?
    private var pending = false
    var guestSize = NSSize(width: 512, height: 342)
    var desktopTransfer: DesktopTransfer? {
        didSet { registerForDraggedTypes([.fileURL]) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSourceOperationMask.contains(.copy), desktopTransfer?.ready == true,
              sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else { return [] }
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        draggingEntered(sender) == .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let desktopTransfer,
              let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        do {
            try desktopTransfer.enqueue(urls)
            return true // Accepted into the inbox, not yet acknowledged by the guest.
        } catch {
            let alert = NSAlert()
            alert.messageText = "Desktop import could not start"
            alert.informativeText = error.localizedDescription
            if let window { alert.beginSheetModal(for: window) }
            return false
        }
    }

    func collectTransferStatus() {
        guard let message = desktopTransfer?.takeMessage() else { return }
        print(message)
        window?.subtitle = message
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        do {
            guard let device = MTLCreateSystemDefaultDevice() else {
                throw MetalFramebufferRenderer.RendererError.unavailable
            }
            renderer = try MetalFramebufferRenderer(device: device)
            let canvas = ScanoutCanvas(frame: bounds, device: device)
            canvas.colorPixelFormat = .bgra8Unorm
            canvas.isPaused = true
            canvas.enableSetNeedsDisplay = true
            canvas.autoResizeDrawable = true
            canvas.autoresizingMask = [.width, .height]
            canvas.delegate = self
            addSubview(canvas)
            self.canvas = canvas
            print("Display renderer: Metal (\(device.name))")
        } catch {
            print("Metal unavailable; using CPU framebuffer presentation: \(error)")
        }
    }

    required init?(coder: NSCoder) { nil }

    func present(_ frame: PackedFramebuffer) {
        guard snapshot != frame else {
            if pending { canvas?.needsDisplay = true }
            return
        }
        snapshot = frame
        if frame.width > 0 && frame.height > 0 {
            guestSize = NSSize(width: frame.width, height: frame.height)
        }
        pending = true
        if let canvas {
            canvas.needsDisplay = true
        } else {
            fallbackImage = cpuImage(frame)
            needsDisplay = true
            pending = false
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        pending = true
        view.needsDisplay = true
    }

    func draw(in view: MTKView) {
        guard let renderer, let snapshot, let drawable = view.currentDrawable,
              let command = renderer.queue.makeCommandBuffer() else { return }
        guard renderer.encode(snapshot, into: drawable.texture, command: command) else {
            // Retry even if this was the final guest frame and no more ticks arrive.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(4)) { [weak self] in
                self?.canvas?.needsDisplay = true
            }
            return
        }
        pending = false
        command.present(drawable)
        command.commit()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard canvas == nil else { return }
        NSColor.black.setFill()
        bounds.fill()
        guard let image = fallbackImage, let context = NSGraphicsContext.current?.cgContext else { return }
        context.interpolationQuality = .none
        let scale = min(bounds.width / guestSize.width, bounds.height / guestSize.height)
        let size = NSSize(width: guestSize.width * scale, height: guestSize.height * scale)
        context.draw(image, in: NSRect(x: (bounds.width - size.width) / 2,
                                     y: (bounds.height - size.height) / 2, width: size.width, height: size.height))
    }

    private func cpuImage(_ frame: PackedFramebuffer) -> CGImage? {
        guard frame.width > 0 && frame.height > 0 else { return nil }
        var pixels = [UInt8](repeating: 255, count: frame.width * frame.height * 4)
        func byte(_ offset: Int) -> UInt32 { offset < frame.bytes.count ? UInt32(frame.bytes[offset]) : 0 }
        for y in 0..<frame.height {
            for x in 0..<frame.width {
                let line = y * frame.rowBytes, bits = frame.bitsPerPixel
                let color: UInt32
                if bits == 32 {
                    let p = line + x * 4
                    color = byte(p + 1) << 16 | byte(p + 2) << 8 | byte(p + 3)
                } else if bits == 16 {
                    let p = byte(line + x * 2) << 8 | byte(line + x * 2 + 1)
                    color = (p >> 10 & 31) << 19 | (p >> 5 & 31) << 11 | (p & 31) << 3
                } else {
                    let bit = x * bits
                    color = frame.palette[Int(byte(line + bit / 8) >> (8 - bits - bit % 8)) & ((1 << bits) - 1)]
                }
                let offset = (y * frame.width + x) * 4
                pixels[offset] = UInt8(truncatingIfNeeded: color >> 16)
                pixels[offset + 1] = UInt8(truncatingIfNeeded: color >> 8)
                pixels[offset + 2] = UInt8(truncatingIfNeeded: color)
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: frame.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
