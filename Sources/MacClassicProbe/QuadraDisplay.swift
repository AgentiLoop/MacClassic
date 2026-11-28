import AppKit
import MacClassicCore

/// Scales the guest frame with nearest-neighbour sampling so 1-bit pixels stay sharp.
@MainActor
private final class PixelView: NSView {
    var image: CGImage? { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
        context.interpolationQuality = .none
        context.setShouldAntialias(false)
        let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        context.draw(image, in: CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                                       width: size.width, height: size.height))
    }
}

/// Live Quadra 700 window: runs the emulator in ~16 ms host slices and shows the DAFB frame.
/// When execution stops (halt or limit) the last frame stays visible and the title shows why.
@MainActor
final class QuadraDisplay: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var machine: Quadra700
    private let limit: UInt64
    private let snapshot: String?
    private var timer: Timer?
    private let imageView = PixelView()
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
    private var recent: [UInt32] = []

    init(machine: Quadra700, limit: Int, snapshot: String?) {
        self.machine = machine
        self.limit = UInt64(limit)
        self.snapshot = snapshot
        super.init()
    }

    func run() {
        let app = NSApplication.shared
        app.delegate = self
        app.setActivationPolicy(.regular)
        let menu = NSMenu(), item = NSMenuItem(), appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = appMenu
        menu.addItem(item)
        app.mainMenu = menu
        window.contentView = imageView
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.title = "Quadra 700 — booting"
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        timer = Timer(timeInterval: 1.0 / 60, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(timer!, forMode: .common)
        app.run()
    }

    @objc private func tick() {
        let deadline = Date().addingTimeInterval(0.014)
        do {
            while Date() < deadline {
                for _ in 0..<20_000 {
                    if machine.executedInstructions >= limit { return finish("instruction limit reached") }
                    recent.append(machine.cpu.programCounter)
                    if recent.count > 24 { recent.removeFirst() }
                    try machine.step()
                }
            }
            refresh()
            window.title = "Quadra 700 — \(machine.executedInstructions / 1_000_000)M instructions, PC $\(hex(machine.cpu.programCounter))"
        } catch {
            finish("halted: \(error)")
        }
    }

    private func refresh() {
        let frame = machine.bus.video.frame()
        guard frame.width > 0, frame.height > 0 else { return }
        var bytes = [UInt8](repeating: 255, count: frame.width * frame.height * 4)
        for (index, pixel) in frame.pixels.enumerated() {
            bytes[index * 4] = UInt8(truncatingIfNeeded: pixel >> 16)
            bytes[index * 4 + 1] = UInt8(truncatingIfNeeded: pixel >> 8)
            bytes[index * 4 + 2] = UInt8(truncatingIfNeeded: pixel)
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        guard let image = CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: frame.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return }
        let size = NSSize(width: frame.width, height: frame.height)
        if window.contentAspectRatio != size {
            window.contentAspectRatio = size
            window.setContentSize(size)
        }
        imageView.image = image
    }

    private func finish(_ reason: String) {
        timer?.invalidate()
        timer = nil
        refresh()
        window.title = "Quadra 700 — \(reason) at PC $\(hex(machine.cpu.programCounter)) after \(machine.executedInstructions) instructions"
        print("Quadra 700 \(reason)")
        print("PC=\(hex(machine.cpu.programCounter)) SR=\(hex(UInt32(machine.cpu.statusRegister))) instructions=\(machine.executedInstructions)")
        print("D: " + (0..<8).map { hex(machine.cpu[data: $0]) }.joined(separator: " "))
        print("A: " + (0..<8).map { hex(machine.cpu[address: $0]) }.joined(separator: " "))
        print("Recent PCs: \(recent.map(hex).joined(separator: " "))")
        if let snapshot { try? saveQuadraScreen(machine.bus.video, to: snapshot) }
        fflush(stdout)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
