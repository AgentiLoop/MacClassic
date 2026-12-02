import AppKit
import MacClassicCore

/// Scales the guest frame with nearest-neighbour sampling so 1-bit pixels stay sharp.
@MainActor
final class PixelView: MetalScreenView {
    var onKey: ((UInt8, Bool) -> Void)?
    /// Called when the mouse is captured or released.
    var onCaptureChange: (() -> Void)?
    var isCaptured: Bool { captured }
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

    /// AppKit does not dispatch a key's release while Command is down, so the guest would
    /// keep the letter of every Command shortcut held, and its keyboard takes no second
    /// press of a key it holds: the same shortcut would do nothing the next time. This
    /// hears those releases. One that reaches `keyUp` as well does no harm; the guest's
    /// keyboard releases only a key it holds.
    private var commandKeyUps: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let commandKeyUps { NSEvent.removeMonitor(commandKeyUps) }
        commandKeyUps = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            if let self, event.modifierFlags.contains(.command), let window = self.window,
               (event.window ?? NSApp.keyWindow) === window, window.firstResponder === self {
                self.keyUp(with: event)
            }
            return event
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Command-Q remains the host's Quit shortcut, and Control-Command combinations are
        // the host's menu shortcuts; every other Command key goes to the guest.
        guard event.modifierFlags.contains(.command), event.keyCode != 12,
              !event.modifierFlags.contains(.control) else { return false }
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
        guard captured, bounds.width > 0, bounds.height > 0 else { return }
        let scale = min(bounds.width / guestSize.width, bounds.height / guestSize.height)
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
            onCaptureChange?()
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
            onCaptureChange?()
        }
        modifiers = []
        buttonDown = false
        remainder = .zero
        onRelease?()
    }

}

/// The live window of either machine. Emulation runs on a `MachineEmulator`'s thread; this
/// class presents its frames and audio, names the disks in the title bar and shows drive
/// activity lights beside it, as the MacMiga and C64 emulators do. Instruction counts,
/// speed and the program counter go to `StatusLog`, not the title. Menus and media are in
/// MachineMedia.swift.
@MainActor
final class MachineDisplay: NSObject, NSApplicationDelegate, NSWindowDelegate {
    /// What is in each drive, by the name shown to the user.
    struct Media {
        var boot: URL?
        var second: URL?
        /// One for each floppy drive.
        var floppies = [URL?](repeating: nil, count: FloppyPort.driveCount)
        var cd: String?
    }

    /// The machine in the window. A change of ROM or of model replaces it (`install`).
    private(set) var engine: any MachineEngine
    private(set) var setup: MachineSetup
    /// An instruction count after which the machine stops, for every machine in this window.
    let limit: UInt64?
    private let snapshot: String?
    private var timer: Timer?
    private var audio: ClassicAudio
    let imageView = PixelView()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
    private(set) var log: StatusLog
    var media: Media
    /// An alert's title and text to show once the window is open.
    var launchNotice: (String, String)?
    var drives = DriveStatus()
    /// The emulator's status has shown the disk that the host put in; until then a
    /// status without it is only out of date, not an eject by Mac OS.
    var floppySeen = [Bool](repeating: true, count: FloppyPort.driveCount), cdSeen = true
    /// Why execution ended; nil while the machine runs.
    private(set) var stopped: String?
    private var checkingQuit = false
    /// Shows an alert that needs an answer and waits for it. Tests answer in its place:
    /// a modal session inside the test runner lets a window server event stop the
    /// runner's own run loop, and the test run then ends early with status 0.
    var runAlert: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    /// The session's end is in the log: closing the window and quitting both pass through here.
    private var ended = false
    let turboItem = NSMenuItem(title: "Turbo", action: #selector(toggleTurbo), keyEquivalent: "t")
    let speedItem = NSMenuItem(title: "Show Speed", action: #selector(toggleSpeed), keyEquivalent: "")
    /// Named after the model's processor upgrade and checked while it is fitted.
    let upgradeItem = NSMenuItem(title: "CPU Upgrade", action: #selector(toggleCPUUpgrade), keyEquivalent: "")
    let discMenu = NSMenu(title: "Insert CD-ROM Disc")
    /// Names the ROM in use, at the top of Machine > ROM.
    let romItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    /// Submenus of images used before, with the UserDefaults key that holds their paths
    /// and, for floppy disks, the drive the submenu inserts into.
    let recentMenus: [(key: String, drive: Int, menu: NSMenu)] =
        (0..<FloppyPort.driveCount).map { ("RecentFloppyDisks", $0, NSMenu(title: "Recent Disks")) }
        + [("RecentCDImages", 0, NSMenu(title: "Recent CD-ROM Images")), ("RecentHardDisks", 0, NSMenu(title: "Recent Hard Disks")),
           ("RecentROMs", 0, NSMenu(title: "Recent ROMs"))]
    private var showSpeed = UserDefaults.standard.bool(forKey: "ShowSpeed")
    private var nextStatus = 0.0, nextLogLine = 0.0
    private var lastStatus = (time: 0.0, instructions: UInt64(0))
    private var speed = 0.0
    private var frameSize = NSSize.zero

    // MARK: Drive lights and speed, in the title bar

    /// Activity lights at the left of the title bar: green while a drive reads, orange while
    /// it writes, gray when idle. The second hard disk has one only while attached, the
    /// floppy drives only when the ROM carries their driver.
    private static let lightNames = ["HD", "HD2", "FD1", "FD2", "CD"]
    private let lightDots = lightNames.map { _ -> NSView in
        let dot = NSView(frame: NSRect(x: 0, y: 8, width: 12, height: 12))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 6
        return dot
    }
    private let lightLabels = lightNames.map { name -> NSTextField in
        let label = NSTextField(labelWithString: name)
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.sizeToFit()
        return label
    }
    private let lightBox = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 28))
    private var lightShown = [Bool?](repeating: nil, count: lightNames.count)
    private var lightState = [NSColor?](repeating: nil, count: lightNames.count)
    private var lightCounts = [(read: Int, written: Int)](repeating: (0, 0), count: lightNames.count)
    private var lightTicks = [Int](repeating: 0, count: lightNames.count)
    private var lightWriting = [Bool](repeating: false, count: lightNames.count)
    /// Top right of the title bar when View > Show Speed is on.
    private let speedLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.alignment = .right
        label.frame = NSRect(x: 0, y: 7, width: 150, height: 14)
        return label
    }()

    /// `engine` is a machine built from `setup` that has not run yet; `limit` is nil to
    /// run until the user quits.
    init(engine: any MachineEngine, setup: MachineSetup, limit: UInt64?, snapshot: String?, media: Media = Media()) {
        self.engine = engine
        self.setup = setup
        self.limit = limit
        audio = ClassicAudio(sampleRate: engine.audioSampleRate, channels: UInt32(engine.audioChannels))
        log = StatusLog(name: engine.machineName.replacingOccurrences(of: " ", with: ""))
        self.snapshot = snapshot
        self.media = media
        super.init()
    }

    /// Connects the window's keyboard, mouse and Desktop Import to the machine in `engine`,
    /// which is not running.
    private func connectEngine() {
        let engine = engine
        imageView.desktopTransfer = engine.media.hardDisk(id: 0)?.desktopTransfer
        imageView.onKey = { code, down in engine.send(.key(code, down)) }
        imageView.onMouse = { dx, dy, down in engine.send(.mouse(dx, dy, down)) }
        imageView.onRelease = { engine.send(.release) }
        imageView.setAccessibilityLabel("\(engine.machineName) display — click to capture mouse; Escape releases")
        romItem.title = setup.romDescription
        drives = engine.collect().drives
    }

    private func startAudio() {
        audio.report = { [weak self] in self?.log.write($0) }
        do { try audio.start() } catch { log.write("Audio unavailable: \(error)") }
    }

    /// Puts another machine in the window and switches it on: the same model around another
    /// ROM, or the other model. The old machine has stopped, and its disks have been moved
    /// to the new one or closed.
    func install(_ new: any MachineEngine, setup: MachineSetup) {
        imageView.releaseInput()
        if new.machineName != engine.machineName {
            audio.stop()
            audio = ClassicAudio(sampleRate: new.audioSampleRate, channels: UInt32(new.audioChannels))
            log = StatusLog(name: new.machineName.replacingOccurrences(of: " ", with: ""))
            startAudio()
        }
        engine = new
        self.setup = setup
        connectEngine()
        if !drives.hasFloppyDrive { media.floppies = media.floppies.map { _ in nil } }
        stopped = nil
        lastStatus = (0, 0)
        speedLabel.stringValue = ""
        updateTitle()
        updateLights()
        engine.start()
    }

    func run() {
        let app = NSApplication.shared
        app.delegate = self
        app.setActivationPolicy(.regular)
        buildMenu()
        connectEngine()
        imageView.onCaptureChange = { [weak self] in self?.updateTitle() }
        window.contentView = imageView
        imageView.setAccessibilityElement(true)
        imageView.setAccessibilityRole(.image)
        window.acceptsMouseMovedEvents = true
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        addTitlebarAccessories()
        updateTitle()
        updateLights()
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(imageView)
        app.activate(ignoringOtherApps: true)
        log.write("Session started. Startup disk: \(media.boot?.path ?? "none")\(upgradeName.map { "; " + $0 } ?? "")\(engine.isTurbo ? "; turbo" : "")")
        startAudio()
        engine.start()
        // Collects audio a frame at a time (16.7 ms) and presents at most 60 frames a second.
        timer = Timer(timeInterval: 1.0 / 120, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(timer!, forMode: .common)
        if let launchNotice { alert(launchNotice.0, launchNotice.1) }
        app.run()
    }

    private func addTitlebarAccessories() {
        for (dot, label) in zip(lightDots, lightLabels) {
            lightBox.addSubview(dot)
            lightBox.addSubview(label)
        }
        let lights = NSTitlebarAccessoryViewController()
        lights.view = lightBox
        lights.layoutAttribute = .leading
        window.addTitlebarAccessoryViewController(lights)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 160, height: 28))
        box.addSubview(speedLabel)
        let status = NSTitlebarAccessoryViewController()
        status.view = box
        status.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(status)
    }

    /// The short name of the processor upgrade, while it is fitted.
    var upgradeName: String? { setup.cpuUpgrade ? setup.model.cpuUpgrade?.short : nil }

    /// Names the disks in the drives, like the other emulators' windows; no counters.
    func updateTitle() {
        let defaults = UserDefaults.standard
        let model = setup.model.rawValue
        defaults.set(setup.resolution ?? setup.model.resolutions[0], forKey: "Resolution.\(model)")
        defaults.set(engine.isTurbo, forKey: "Turbo.\(model)")
        defaults.set(setup.cpuUpgrade, forKey: "CPUUpgrade.\(model)")
        defaults.set(media.second?.path, forKey: "SecondDisk.\(model)")
        for drive in media.floppies.indices {
            defaults.set(media.floppies[drive]?.path, forKey: "Floppy\(drive).\(model)")
        }
        var parts = [engine.machineName + (upgradeName.map { " + " + $0 } ?? "")]
        if let boot = media.boot { parts.append("HD: " + boot.lastPathComponent) }
        if let second = media.second { parts.append("HD2: " + second.lastPathComponent) }
        if drives.hasFloppyDrive {
            for (drive, floppy) in media.floppies.enumerated() { parts.append("FD\(drive + 1): " + (floppy?.lastPathComponent ?? "empty")) }
        }
        parts.append("CD: " + (media.cd ?? "empty"))
        if engine.isTurbo { parts.append("Turbo") }
        if let stopped { parts.append(Self.summary(of: stopped)) }
        if imageView.isCaptured { parts.append("Esc releases the mouse") }
        window.title = parts.joined(separator: "   ")
    }

    private static func summary(of reason: String) -> String {
        if reason.hasPrefix("halted") { return "Halted" }
        if reason.hasPrefix("CPU stopped") { return "Shut Down" }
        return reason.prefix(1).uppercased() + reason.dropFirst()
    }

    private func updateLights() {
        let activity = [drives.boot, drives.second] + drives.floppies + [drives.cd]
        let shown = [drives.boot.present, drives.second.present] + drives.floppies.map { _ in drives.hasFloppyDrive } + [true]
        var relayout = false
        for index in activity.indices {
            if lightShown[index] != shown[index] {
                lightShown[index] = shown[index]
                lightDots[index].isHidden = !shown[index]
                lightLabels[index].isHidden = !shown[index]
                relayout = true
            }
            let counts = (read: activity[index].read, written: activity[index].written)
            if counts != lightCounts[index] {
                lightWriting[index] = counts.written != lightCounts[index].written
                lightCounts[index] = counts
                lightTicks[index] = 12 // a tenth of a second, so that one sector shows
            } else if lightTicks[index] > 0 {
                lightTicks[index] -= 1
            }
            let color: NSColor = lightTicks[index] == 0 ? .systemGray : lightWriting[index] ? .systemOrange : .systemGreen
            if lightState[index] != color {
                lightState[index] = color
                lightDots[index].layer?.backgroundColor = color.cgColor
            }
            let state = lightTicks[index] == 0 ? (activity[index].present ? "idle" : "empty") : lightWriting[index] ? "writing" : "reading"
            let help = "\(Self.lightNames[index]): \(state)"
            if lightDots[index].toolTip != help {
                lightDots[index].toolTip = help
                lightLabels[index].toolTip = help
            }
        }
        if relayout {
            var x: CGFloat = 6
            for index in shown.indices where shown[index] {
                lightDots[index].frame.origin.x = x
                lightLabels[index].frame.origin = NSPoint(x: x + 15, y: 7)
                x += 15 + lightLabels[index].frame.width + 8
            }
            lightBox.setFrameSize(NSSize(width: x, height: 28))
        }
    }

    @objc private func tick() {
        guard !checkingQuit else { return }
        let output = engine.collect()
        imageView.collectTransferStatus()
        for chunk in output.audio { audio.enqueue(chunk) }
        if let video = output.video { refresh(video) }
        if output.drives != drives {
            drives = output.drives
            noticeEjects()
        }
        updateLights()
        if let reason = output.reason, stopped == nil { return finish(reason) }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= nextStatus, stopped == nil else { return }
        nextStatus = now + 1
        let elapsed = now - lastStatus.time
        speed = lastStatus.time > 0 && elapsed > 0 && output.instructions >= lastStatus.instructions
            ? Double(output.instructions - lastStatus.instructions) / elapsed / 1e6 : 0
        lastStatus = (now, output.instructions)
        speedLabel.stringValue = showSpeed && speed > 0 ? String(format: "%.1f MIPS", speed) : ""
        if now >= nextLogLine {
            nextLogLine = now + 10
            log.write(String(format: "running  %lluM instructions  %.1f MIPS  PC $%@%@", output.instructions / 1_000_000, speed,
                             hex(output.pc), engine.isTurbo ? "  turbo" : ""))
        }
    }

    /// Mac OS ejected a disk (dragged to the Trash, Put Away, Eject Disk): the drive is empty.
    private func noticeEjects() {
        UserDefaults.standard.set(drives.cdImagePath, forKey: "CDImage.\(setup.model.rawValue)")
        var changed = false
        for drive in media.floppies.indices {
            if drives.floppies[drive].present { floppySeen[drive] = true } else if floppySeen[drive], let floppy = media.floppies[drive] {
                log.write("Floppy disk in drive \(drive + 1) ejected by Mac OS: \(floppy.path)")
                media.floppies[drive] = nil
                changed = true
            }
        }
        if drives.cd.present { cdSeen = true } else if cdSeen, let cd = media.cd {
            log.write("CD-ROM ejected by Mac OS: \(cd)")
            media.cd = nil
            changed = true
        }
        if changed { updateTitle() }
    }

    private func refresh(_ frame: PackedFramebuffer) {
        let size = NSSize(width: frame.width, height: frame.height)
        // A machine put in the window later can have another screen of the same shape.
        if frame.width > 0 && frame.height > 0 && frameSize != size {
            frameSize = size
            window.contentAspectRatio = size
            window.contentMinSize = size
            // The compact Macintosh screen opens at twice its size.
            let scale: CGFloat = frame.width < 640 ? 2 : 1
            window.setContentSize(NSSize(width: size.width * scale, height: size.height * scale))
            window.center()
        }
        imageView.present(frame)
    }

    /// Called once the emulation thread has stopped, so the machine is no longer mutated.
    private func finish(_ reason: String) {
        imageView.releaseInput()
        stopped = reason
        audio.finish()
        let report = engine.stopReport
        for line in ["\(engine.machineName) \(reason)"] + report {
            print(line)
            log.write(line)
        }
        if let snapshot { try? engine.saveScreen(to: snapshot) }
        fflush(stdout)
        speedLabel.stringValue = ""
        updateTitle()
        guard reason.hasPrefix("halted") else { return }
        // The title no longer carries the reason, so say it.
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "The \(engine.machineName) halted"
        alert.informativeText = "\(reason.dropFirst("halted: ".count))\n\n\(report.first ?? ""). The registers are in the log. Disk images stay open until you quit or restart the Macintosh."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Show Log")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertSecondButtonReturn { self?.showLog() }
        }
    }

    /// Runs the machine again after a halt or shutdown, once it has been reset.
    func resumeIfStopped() {
        guard !engine.isActive else { return }
        stopped = nil
        lastStatus = (0, 0)
        engine.start()
        updateTitle()
    }

    @objc func toggleTurbo() {
        engine.isTurbo.toggle()
        turboItem.state = engine.isTurbo ? .on : .off
        log.write("Turbo \(engine.isTurbo ? "on" : "off")")
        updateTitle()
    }

    @objc func toggleSpeed() {
        showSpeed.toggle()
        UserDefaults.standard.set(showSpeed, forKey: "ShowSpeed")
        speedItem.state = showSpeed ? .on : .off
        speedLabel.stringValue = showSpeed && speed > 0 && stopped == nil ? String(format: "%.1f MIPS", speed) : ""
    }

    @objc func showLog() { NSWorkspace.shared.activateFileViewerSelecting([log.url]) }

    func windowDidResignKey(_ notification: Notification) { imageView.releaseInput() }
    func windowWillClose(_ notification: Notification) { imageView.releaseInput() }
    func applicationWillResignActive(_ notification: Notification) { imageView.releaseInput() }
    /// Stops the machine and closes every disk image, asking first when Mac OS still has a
    /// writable disk mounted; `verb` is what the user is doing, for that alert's button.
    /// Nil when the machine goes on as before; otherwise whether the disks were closed
    /// without a guest shutdown. The machine then stays stopped: quit or `install` next.
    func closeMachine(verb: String) -> Bool? {
        guard !checkingQuit else { return nil }
        checkingQuit = true
        defer { checkingQuit = false }
        imageView.releaseInput()
        let wasRunning = engine.isActive
        guard engine.stopAndWait() else {
            let alert = NSAlert()
            alert.messageText = "Waiting for disk I/O to finish"
            alert.informativeText = "The emulator has not stopped yet. The image remains open; try again once I/O completes."
            _ = runAlert(alert)
            return nil
        }
        let machine = engine.media
        let disks = machine.hardDisks
        let floppyMounted = machine.floppyDrives.contains { $0.heldByGuest && $0.disk?.locked == false }
        var force = false
        if !disks.allSatisfy({ $0.canEject }) || floppyMounted {
            let alert = NSAlert()
            alert.messageText = "Shut down the emulated Mac first"
            alert.informativeText = "A writable disk is still mounted, dirty, or its unmount state cannot be verified. Choose Shut Down inside the guest first. Going on anyway can lose data or corrupt the disk."
            alert.addButton(withTitle: "Return to Mac")
            alert.addButton(withTitle: "\(verb) Anyway (Unsafe)")
            guard runAlert(alert) == .alertSecondButtonReturn else {
                if wasRunning { engine.start() }
                return nil
            }
            force = true
        }
        do {
            for disk in disks { try disk.eject(force: force) }
            // The machine is stopped, so this takes effect at once.
            engine.apply(.closeRemovableMedia)
            return force
        } catch {
            // Do not resume after a partially successful multi-disk close.
            let alert = NSAlert()
            alert.messageText = "Unable to close disk image"
            alert.informativeText = "The emulator remains stopped. \(error)"
            _ = runAlert(alert)
            return nil
        }
    }

    private func prepareToQuit() -> Bool {
        guard let force = closeMachine(verb: "Quit") else { return false }
        timer?.invalidate()
        timer = nil
        if !ended { log.write("Session ended\(force ? " without a guest shutdown" : "").") }
        ended = true
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        prepareToQuit() ? .terminateNow : .terminateCancel
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { prepareToQuit() }

    func applicationWillTerminate(_ notification: Notification) {
        imageView.releaseInput()
        timer?.invalidate()
        audio.stop()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
