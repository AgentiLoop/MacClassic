import AppKit
import Carbon.HIToolbox
import MacClassicCore

func screenImage(_ bus: MacintoshBus) -> CGImage {
    let data = Data(bus.screenPixels()) as CFData
    let provider = CGDataProvider(data: data)!
    return CGImage(width: bus.displayWidth, height: bus.displayHeight,
                   bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: bus.displayWidth,
                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}

func saveScreen(_ bus: MacintoshBus, to path: String) throws {
    let bitmap = NSBitmapImageRep(cgImage: screenImage(bus))
    try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    print("Saved framebuffer to \(path), base $\(hex(bus.screenBase))")
}

@MainActor
private final class ScreenView: MetalScreenView {
    var onKey: ((UInt8, Bool) -> Void)?
    var onMouse: ((Int, Int, Bool) -> Void)?
    var onRelease: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var inputReleased = true
    private var mouseDown = false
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

    private func captureMouse() {
        guard inputReleased, window?.isKeyWindow == true else { return }
        guard CGAssociateMouseAndMouseCursorPosition(0) == .success else { return }
        inputReleased = false
        remainder = .zero
        NSCursor.hide()
    }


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
        guard !inputReleased, bounds.width > 0, bounds.height > 0 else { return }
        let scale = min(bounds.width / guestSize.width, bounds.height / guestSize.height)
        remainder.x += event.deltaX / scale
        remainder.y += event.deltaY / scale
        let dx = Int(remainder.x), dy = Int(remainder.y)
        remainder.x -= CGFloat(dx)
        remainder.y -= CGFloat(dy)
        onMouse?(dx, dy, mouseDown)
    }

    override func mouseMoved(with event: NSEvent) { moveMouse(event) }
    override func mouseDragged(with event: NSEvent) { moveMouse(event) }
    override func rightMouseDragged(with event: NSEvent) { moveMouse(event) }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if inputReleased {
            captureMouse()
            flagsChanged(with: event)
            return // The capture click is not a guest click.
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
        guard !inputReleased else { return }
        inputReleased = true
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
        modifiers = []
        mouseDown = false
        remainder = .zero
        onRelease?()
    }

    func refresh(_ bus: MacintoshBus) {
        present(bus.packedFramebuffer())
        collectTransferStatus()
    }
}

@MainActor
final class ClassicDisplay: NSObject, NSWindowDelegate, NSApplicationDelegate {
    private var machine: MacintoshClassic
    private let limit: UInt64
    private let snapshot: String?
    private var timer: Timer?
    private var checkingQuit = false
    private let screen = ScreenView()
    private let audio = ClassicAudio()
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
        app.delegate = self
        app.setActivationPolicy(.regular)
        let menu = NSMenu()
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit MacClassic", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        app.mainMenu = menu
        screen.desktopTransfer = machine.bus.scsi.disk?.desktopTransfer
        window.title = "MacClassic — keyboard and mouse enabled"
        screen.onKey = { [weak self] code, down in self?.machine.bus.adb.key(code, down: down) }
        screen.onMouse = { [weak self] dx, dy, down in self?.machine.bus.adb.mouse(dx: dx, dy: dy, down: down) }
        screen.onRelease = { [weak self] in self?.machine.bus.adb.releaseInput() }
        window.acceptsMouseMovedEvents = true
        window.contentView = screen
        window.makeFirstResponder(screen)
        let size = NSSize(width: machine.bus.displayWidth, height: machine.bus.displayHeight)
        window.contentAspectRatio = size
        window.contentMinSize = size
        if machine.bus.videoMode != .classic {
            window.setContentSize(size)
            window.title = "MacClassic — experimental \(machine.bus.displayWidth)×\(machine.bus.displayHeight) monochrome"
        }
        window.isReleasedWhenClosed = false
        window.delegate = self
        screen.refresh(machine.bus)
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        do { try audio.start() }
        catch { print("Unable to start audio output: \(error)") }
        // One emulated raster frame per host tick, including its sound samples.
        timer = Timer(timeInterval: Double(MacintoshClassic.clocksPerFrame) / 7_833_600,
                      target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(timer!, forMode: .common)
        app.run()
        screen.releaseInput()
        audio.stop()
        timer?.invalidate()
    }

    @objc private func tick() {
        guard !checkingQuit else { return }
        let end = machine.elapsedClocks + UInt64(MacintoshClassic.clocksPerFrame)
        do {
            while machine.elapsedClocks < end && machine.executedInstructions < limit {
                try machine.step()
                if machine.cpu.isStopped && machine.cpu.statusRegister & 0x0700 == 0x0700 {
                    finish("CPU stopped")
                    if machine.bus.scsi.disk?.canEject == true {
                        do {
                            try machine.bus.scsi.disk?.eject()
                            window.title = "MacClassic — CPU stopped; disk image closed"
                        } catch {
                            window.title = "MacClassic — disk close failed: \(error)"
                        }
                    }
                    return
                }
            }
            if machine.executedInstructions >= limit {
                finish("Instruction limit reached — not boot verification")
            } else {
                audio.enqueue(machine.drainAudio())
                screen.refresh(machine.bus)
            }
        } catch {
            finish("Execution halted: \(error)")
        }
    }

    private func finish(_ reason: String) {
        timer?.invalidate()
        timer = nil
        audio.enqueue(machine.drainAudio())
        audio.finish()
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

    private func prepareToQuit() -> Bool {
        guard !checkingQuit else { return false }
        checkingQuit = true
        defer { checkingQuit = false }
        screen.releaseInput()
        var force = false
        if machine.bus.scsi.disk?.canEject == false {
            let alert = NSAlert()
            alert.messageText = "Shut down the emulated Mac first"
            alert.informativeText = "The writable disk is still mounted, dirty, or its unmount state cannot be verified. Choose Shut Down inside the guest, then quit. Quitting anyway can lose data or corrupt the disk."
            alert.addButton(withTitle: "Return to Mac")
            alert.addButton(withTitle: "Quit Anyway (Unsafe)")
            guard alert.runModal() == .alertSecondButtonReturn else { return false }
            force = true
        }
        do {
            try machine.bus.scsi.disk?.eject(force: force)
            timer?.invalidate()
            timer = nil
            return true
        } catch {
            let alert = NSAlert()
            alert.messageText = "Unable to close disk image"
            alert.informativeText = String(describing: error)
            alert.runModal()
            return false
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        prepareToQuit() ? .terminateNow : .terminateCancel
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { prepareToQuit() }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        audio.stop()
        screen.releaseInput()
    }

    func applicationDidResignActive(_ notification: Notification) {
        screen.releaseInput()
    }

    func windowDidResignKey(_ notification: Notification) {
        screen.releaseInput()
    }

    func windowWillClose(_ notification: Notification) {
        screen.releaseInput()
        audio.stop()
        timer?.invalidate()
        NSApplication.shared.stop(nil)
        let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                                      modifierFlags: [], timestamp: 0, windowNumber: 0,
                                      context: nil, subtype: 0, data1: 0, data2: 0)!
        NSApplication.shared.postEvent(event, atStart: true)
    }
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
