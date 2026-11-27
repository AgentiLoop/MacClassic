import AppKit
import MacClassicCore

func screenImage(_ bus: MacintoshBus) -> CGImage {
    let data = Data(bus.screenPixels()) as CFData
    let provider = CGDataProvider(data: data)!
    return CGImage(width: MacintoshBus.screenWidth, height: MacintoshBus.screenHeight,
                   bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: MacintoshBus.screenWidth,
                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}

func saveScreen(_ bus: MacintoshBus, to path: String) throws {
    let bitmap = NSBitmapImageRep(cgImage: screenImage(bus))
    try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    print("Saved framebuffer to \(path), base $\(hex(bus.screenBase))")
}

@MainActor
private final class ScreenView: NSView {
    var image: NSImage?
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        NSGraphicsContext.current?.imageInterpolation = .none
        image?.draw(in: bounds, from: .zero, operation: .copy, fraction: 1,
                    respectFlipped: true, hints: nil)
    }

    func refresh(_ bus: MacintoshBus) {
        image = NSImage(cgImage: screenImage(bus), size: NSSize(width: 512, height: 342))
        needsDisplay = true
    }
}

@MainActor
final class ClassicDisplay: NSObject, NSWindowDelegate {
    private var machine: MacintoshClassic
    private let limit: UInt64
    private let snapshot: String?
    private var timer: Timer?
    private let screen = ScreenView()
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 684),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)

    init(machine: MacintoshClassic, limit: Int, snapshot: String?) {
        self.machine = machine
        self.limit = UInt64(limit)
        self.snapshot = snapshot
        super.init()
    }

    func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let menu = NSMenu()
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit MacClassic", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        app.mainMenu = menu
        window.title = "MacClassic — ROM execution (not booted)"
        window.contentView = screen
        window.contentAspectRatio = NSSize(width: 512, height: 342)
        window.contentMinSize = NSSize(width: 512, height: 342)
        window.isReleasedWhenClosed = false
        window.delegate = self
        screen.refresh(machine.bus)
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        // One emulated raster frame per host tick; no catch-up or audio synchronization yet.
        timer = Timer(timeInterval: Double(MacintoshClassic.clocksPerFrame) / 7_833_600,
                      target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(timer!, forMode: .common)
        app.run()
        timer?.invalidate()
    }

    @objc private func tick() {
        let end = machine.elapsedClocks + UInt64(MacintoshClassic.clocksPerFrame)
        do {
            while machine.elapsedClocks < end && machine.executedInstructions < limit {
                try machine.step()
                if machine.cpu.isStopped && machine.cpu.statusRegister & 0x0700 == 0x0700 {
                    finish("CPU stopped")
                    return
                }
            }
            if machine.executedInstructions >= limit {
                finish("Instruction limit reached — not boot verification")
            } else {
                screen.refresh(machine.bus)
            }
        } catch {
            finish("Execution halted: \(error)")
        }
    }

    private func finish(_ reason: String) {
        timer?.invalidate()
        timer = nil
        screen.refresh(machine.bus)
        window.title = "MacClassic — \(reason)"
        print(reason)
        report(machine)
        if let snapshot {
            do { try saveScreen(machine.bus, to: snapshot) }
            catch { print("Unable to save framebuffer: \(error)") }
        }
        fflush(stdout)
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        NSApplication.shared.stop(nil)
        let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                                      modifierFlags: [], timestamp: 0, windowNumber: 0,
                                      context: nil, subtype: 0, data1: 0, data2: 0)!
        NSApplication.shared.postEvent(event, atStart: true)
    }
}
