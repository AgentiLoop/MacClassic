import AppKit
import MacClassicCore

/// Scales the guest frame with nearest-neighbour sampling so 1-bit pixels stay sharp.
@MainActor
private final class PixelView: NSView {
    var image: CGImage? { didSet { needsDisplay = true } }
    var onKey: ((UInt8, Bool) -> Void)?
    var onMouse: ((Int, Int, Bool) -> Void)?
    var onRelease: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var captured = false
    private var buttonDown = false
    private var remainder = NSPoint.zero
    private var modifiers: NSEvent.ModifierFlags = []
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow,
            .inVisibleRect, .enabledDuringMouseDrag], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    private func guestKey(_ code: UInt16) -> UInt8? {
        // Handler-1 keyboard arrow codes, matching the existing ADB device.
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
        if event.keyCode == 53 && captured { releaseInput(); return }
        if !event.isARepeat, let code = guestKey(event.keyCode) { onKey?(code, true) }
    }

    override func keyUp(with event: NSEvent) {
        if let code = guestKey(event.keyCode) { onKey?(code, false) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Command-Q remains the host's Quit shortcut.
        guard event.modifierFlags.contains(.command), event.keyCode != 12 else { return false }
        keyDown(with: event)
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        for (flag, code): (NSEvent.ModifierFlags, UInt8) in [(.command, 0x37),
            (.shift, 0x38), (.capsLock, 0x39), (.option, 0x3A), (.control, 0x36)] {
            if modifiers.contains(flag) != event.modifierFlags.contains(flag) {
                onKey?(code, event.modifierFlags.contains(flag))
            }
        }
        modifiers = event.modifierFlags
    }

    private func moveMouse(_ event: NSEvent) {
        guard captured, let image, bounds.width > 0, bounds.height > 0 else { return }
        let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        remainder.x += event.deltaX / scale
        remainder.y += event.deltaY / scale
        let dx = Int(remainder.x), dy = Int(remainder.y)
        remainder.x -= CGFloat(dx)
        remainder.y -= CGFloat(dy)
        onMouse?(dx, dy, buttonDown)
    }

    override func mouseMoved(with event: NSEvent) { moveMouse(event) }
    override func mouseDragged(with event: NSEvent) { moveMouse(event) }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if !captured {
            guard window?.isKeyWindow == true, CGAssociateMouseAndMouseCursorPosition(0) == .success else { return }
            captured = true
            remainder = .zero
            NSCursor.hide()
            flagsChanged(with: event)
            return // Capture click is not sent to the guest.
        }
        buttonDown = true
        onMouse?(0, 0, true)
    }

    override func mouseUp(with event: NSEvent) {
        guard buttonDown else { return }
        buttonDown = false
        onMouse?(0, 0, false)
    }

    func releaseInput() {
        if captured {
            captured = false
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.unhide()
        }
        modifiers = []
        buttonDown = false
        remainder = .zero
        onRelease?()
    }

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

/// Live Quadra 700 window: short CPU slices keep input responsive; presentation runs separately.
/// When execution stops (halt or limit) the last frame stays visible and the title shows why.
@MainActor
final class QuadraDisplay: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var machine: Quadra700
    private let limit: UInt64?
    private let snapshot: String?
    private var timer: Timer?
    private let audio = ClassicAudio(sampleRate: Double(EASC.sampleRate), channels: 2)
    private var clockOrigin = ProcessInfo.processInfo.systemUptime
    private var instructionOrigin: UInt64 = 0
    private let imageView = PixelView()
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
    private var recent: [UInt32] = []
    private var nextRefresh = 0.0
    private var nextTitle = 0.0
    private var displayedBytes = Data()
    private var displayedWidth = 0
    private var displayedHeight = 0
    private var displayedRowBytes = 0
    private var displayedDirect = false

    init(machine: Quadra700, limit: Int, snapshot: String?) {
        self.machine = machine
        self.limit = limit == 0 ? nil : UInt64(limit)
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
        imageView.onKey = { [weak self] code, down in self?.machine.bus.adb.key(code, down: down) }
        imageView.onMouse = { [weak self] dx, dy, down in self?.machine.bus.adb.mouse(dx: dx, dy: dy, down: down) }
        imageView.onRelease = { [weak self] in self?.machine.bus.adb.releaseInput() }
        window.contentView = imageView
        imageView.setAccessibilityElement(true)
        imageView.setAccessibilityRole(.image)
        imageView.setAccessibilityLabel("Quadra display — click to capture mouse; Escape releases")
        window.acceptsMouseMovedEvents = true
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.title = "Quadra 700 — booting"
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(imageView)
        app.activate(ignoringOtherApps: true)
        do { try audio.start() } catch { print("Quadra audio unavailable: \(error)") }
        clockOrigin = ProcessInfo.processInfo.systemUptime
        instructionOrigin = machine.executedInstructions
        scheduleTick(after: 1.0 / 240)
        app.run()
    }

    private func scheduleTick(after delay: Double) {
        timer = Timer(timeInterval: delay, target: self, selector: #selector(tick), userInfo: nil, repeats: false)
        RunLoop.main.add(timer!, forMode: .common)
    }

    @objc private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let rate = Double(Quadra700.instructionsPerFrame) * 60
        var target = instructionOrigin + UInt64(max(0, now - clockOrigin) * rate)
        // Do not accumulate unbounded catch-up work after a host pause or debugger stop.
        if target > machine.executedInstructions + 600_000 {
            target = machine.executedInstructions + 600_000
            instructionOrigin = target
            clockOrigin = now
        }
        let deadline = now + 0.006
        do {
            while machine.executedInstructions < target && ProcessInfo.processInfo.systemUptime < deadline {
                recent.append(machine.cpu.programCounter)
                if recent.count > 24 { recent.removeFirst() }
                if let limit, machine.executedInstructions >= limit { return finish("instruction limit reached") }
                let untilAudio = Quadra700.instructionsPerFrame - machine.executedInstructions % Quadra700.instructionsPerFrame
                let count = min(2_000, target - machine.executedInstructions, untilAudio,
                                (limit ?? UInt64.max) - machine.executedInstructions)
                try machine.run(instructions: Int(count))
                if machine.executedInstructions % Quadra700.instructionsPerFrame == 0 {
                    audio.enqueue(machine.bus.easc.drainSpeakerAudio())
                }
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now >= nextRefresh {
                nextRefresh = now + 1.0 / 30
                refresh()
            }
            if now >= nextTitle {
                nextTitle = now + 1
                window.title = "Quadra 700 — \(machine.executedInstructions / 1_000_000)M instructions\(limit == nil ? " (unlimited)" : ""), PC $\(hex(machine.cpu.programCounter))"
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - clockOrigin
            let emulated = (Double(machine.executedInstructions) - Double(instructionOrigin)) / rate
            scheduleTick(after: emulated < elapsed ? 0.0001 : 1.0 / 240)
        } catch {
            finish("halted: \(error)")
        }
    }

    private func refresh() {
        let video = machine.bus.video
        let width = min(video.width, 2048), height = min(video.height, 2048)
        guard video.displayEnabled, width > 0, height > 0 else { return }
        let start = Int(video.base), row = video.rowBytes
        let direct = video.bitsPerPixel == 32 && row >= width * 4
            && start + (height - 1) * row + width * 4 <= video.vramCapacity
        let data: Data
        let imageRow: Int
        if direct {
            // Guest millions pixels are already xRGB: copy the raster without decoding
            // every pixel and then converting it back into bytes on the main thread.
            data = video.vram.withUnsafeBytes {
                Data(bytes: $0.baseAddress!.advanced(by: start), count: (height - 1) * row + width * 4)
            }
            imageRow = row
        } else {
            let frame = video.frame()
            var bytes = [UInt8](repeating: 255, count: width * height * 4)
            for (index, pixel) in frame.pixels.enumerated() {
                bytes[index * 4] = UInt8(truncatingIfNeeded: pixel >> 16)
                bytes[index * 4 + 1] = UInt8(truncatingIfNeeded: pixel >> 8)
                bytes[index * 4 + 2] = UInt8(truncatingIfNeeded: pixel)
            }
            data = Data(bytes)
            imageRow = width * 4
        }
        guard data != displayedBytes || width != displayedWidth || height != displayedHeight
            || imageRow != displayedRowBytes || direct != displayedDirect else { return }
        let provider = CGDataProvider(data: data as CFData)!
        guard let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: imageRow, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: direct ? CGImageAlphaInfo.noneSkipFirst.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return }
        displayedBytes = data
        displayedWidth = width
        displayedHeight = height
        displayedRowBytes = imageRow
        displayedDirect = direct
        let size = NSSize(width: width, height: height)
        if window.contentAspectRatio != size {
            window.contentAspectRatio = size
            window.setContentSize(size)
        }
        imageView.image = image
    }

    private func finish(_ reason: String) {
        imageView.releaseInput()
        timer?.invalidate()
        timer = nil
        audio.enqueue(machine.bus.easc.drainSpeakerAudio())
        audio.finish()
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

    func windowDidResignKey(_ notification: Notification) { imageView.releaseInput() }
    func windowWillClose(_ notification: Notification) { imageView.releaseInput() }
    func applicationWillResignActive(_ notification: Notification) { imageView.releaseInput() }
    func applicationWillTerminate(_ notification: Notification) {
        imageView.releaseInput()
        audio.stop()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
