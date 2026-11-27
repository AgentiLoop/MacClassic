import AppKit
import Carbon.HIToolbox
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
    var onKey: ((UInt8, Bool) -> Void)?
    var onMouse: ((Int, Int, Bool) -> Void)?
    var onRelease: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var hostCursorHidden = false
    private var inputReleased = false {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    private var mouseDown = false
    private var remainder = NSPoint.zero
    private var modifiers: NSEvent.ModifierFlags = []
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate,
                                  .activeInKeyWindow, .inVisibleRect, .enabledDuringMouseDrag],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        updateHostCursor()
    }

    private static let invisibleCursor = NSCursor(
        image: NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in true },
        hotSpot: .zero)

    override func resetCursorRects() {
        let cursor = !inputReleased && window?.isKeyWindow == true
            ? Self.invisibleCursor : NSCursor.arrow
        addCursorRect(visibleRect, cursor: cursor)
    }

    override func cursorUpdate(with event: NSEvent) { updateHostCursor() }

    private func setHostCursorHidden(_ hidden: Bool) {
        if hostCursorHidden != hidden {
            hostCursorHidden = hidden
            window?.invalidateCursorRects(for: self)
        }
        (hidden ? Self.invisibleCursor : NSCursor.arrow).set()
    }

    func updateHostCursor() {
        guard !inputReleased, let window, window.isKeyWindow else {
            setHostCursorHidden(false)
            return
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        setHostCursorHidden(visibleRect.contains(point))
    }

    override func mouseEntered(with event: NSEvent) { updateHostCursor() }
    override func mouseExited(with event: NSEvent) { setHostCursorHidden(false) }

    private func guestKey(_ code: UInt16) -> UInt8? {
        // Handler-1 ADB keyboards use the original compact keyboard arrow codes.
        switch code {
        case 123: return 0x3B
        case 124: return 0x3C
        case 125: return 0x3D
        case 126: return 0x3E
        case 0...53, 65...92: return UInt8(code)
        default: return nil
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) {
            releaseInput()
            return
        }
        guard !inputReleased else { return }
        if !event.isARepeat, let code = guestKey(event.keyCode) { onKey?(code, true) }
    }

    override func keyUp(with event: NSEvent) {
        guard !inputReleased, event.keyCode != UInt16(kVK_Escape) else { return }
        if let code = guestKey(event.keyCode) { onKey?(code, false) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == UInt16(kVK_Escape) {
            keyDown(with: event)
            return true
        }
        // Leave Command-Q to the host; forward other Command combinations.
        guard !inputReleased, event.modifierFlags.contains(.command), event.keyCode != 12 else { return false }
        keyDown(with: event)
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        guard !inputReleased else { return }
        for (flag, code): (NSEvent.ModifierFlags, UInt8) in [(.command, 0x37),
                (.shift, 0x38), (.capsLock, 0x39), (.option, 0x3A), (.control, 0x36)] {
            if modifiers.contains(flag) != event.modifierFlags.contains(flag) {
                onKey?(code, event.modifierFlags.contains(flag))
            }
        }
        modifiers = event.modifierFlags
    }

    private func moveMouse(_ event: NSEvent) {
        updateHostCursor()
        guard !inputReleased, bounds.width > 0, bounds.height > 0 else { return }
        remainder.x += event.deltaX * 512 / bounds.width
        remainder.y += event.deltaY * 342 / bounds.height
        let dx = Int(remainder.x), dy = Int(remainder.y)
        remainder.x -= CGFloat(dx)
        remainder.y -= CGFloat(dy)
        onMouse?(dx, dy, mouseDown)
    }

    override func mouseMoved(with event: NSEvent) { moveMouse(event) }
    override func mouseDragged(with event: NSEvent) { moveMouse(event) }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if inputReleased {
            inputReleased = false
            flagsChanged(with: event)
            updateHostCursor()
            return // The resume click is not a guest click.
        }
        mouseDown = true
        onMouse?(0, 0, true)
    }
    override func mouseUp(with event: NSEvent) {
        guard !inputReleased, mouseDown else { return }
        mouseDown = false
        onMouse?(0, 0, false)
    }

    func releaseInput() {
        inputReleased = true
        setHostCursorHidden(false)
        modifiers = []
        mouseDown = false
        remainder = .zero
        onRelease?()
    }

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
        window.title = "MacClassic — keyboard and mouse enabled"
        screen.onKey = { [weak self] code, down in self?.machine.bus.adb.key(code, down: down) }
        screen.onMouse = { [weak self] dx, dy, down in self?.machine.bus.adb.mouse(dx: dx, dy: dy, down: down) }
        screen.onRelease = { [weak self] in self?.machine.bus.adb.releaseInput() }
        window.acceptsMouseMovedEvents = true
        window.contentView = screen
        window.makeFirstResponder(screen)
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

    func windowDidBecomeKey(_ notification: Notification) {
        screen.updateHostCursor()
    }

    func windowDidResignKey(_ notification: Notification) {
        screen.releaseInput()
    }

    func windowWillClose(_ notification: Notification) {
        screen.releaseInput()
        timer?.invalidate()
        NSApplication.shared.stop(nil)
        let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                                      modifierFlags: [], timestamp: 0, windowNumber: 0,
                                      context: nil, subtype: 0, data1: 0, data2: 0)!
        NSApplication.shared.postEvent(event, atStart: true)
    }
}
