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

/// Runs a Quadra 700 on its own thread at the emulated rate, so that drawing, AppKit
/// events and audio scheduling on the main thread neither slow the CPU nor wait behind it.
/// The main thread only exchanges input, commands, frames, audio and status through `lock`.
final class QuadraEmulator: @unchecked Sendable {
    enum Input {
        case key(UInt8, Bool), mouse(Int, Int, Bool), release
        /// Work on the machine between instructions: media changes, attaching disks, reset.
        case command(@Sendable (inout Quadra700) -> Void)
    }

    /// What the drives hold and how much they have moved, for the title and drive lights.
    struct Drives: Equatable {
        struct Activity: Equatable {
            var present = false
            var read = 0
            var written = 0
        }
        var boot = Activity(), second = Activity(), cd = Activity()
        /// One for each floppy drive.
        var floppies = [Activity](repeating: Activity(), count: FloppyPort.driveCount)
        var hasFloppyDrive = false
        /// Mac OS has the floppy in that drive mounted, or the CD locked in.
        var floppyHeld = [Bool](repeating: false, count: FloppyPort.driveCount), cdHeld = false
        /// No writable hard disk is mounted or dirty, as far as its volume flags say.
        var disksClean = true

        init() {}
        init(_ machine: Quadra700) {
            func disk(_ id: Int) -> Activity {
                guard let disk = machine.bus.scsi.targets[id] else { return Activity() }
                return Activity(present: true, read: disk.bytesRead, written: disk.bytesWritten)
            }
            boot = disk(0)
            second = disk(1)
            floppies = machine.bus.floppies.map { Activity(present: $0.disk != nil, read: $0.sectorsRead, written: $0.sectorsWritten) }
            hasFloppyDrive = machine.bus.hasFloppyDrive
            floppyHeld = machine.bus.floppies.map(\.heldByGuest)
            if let drive = machine.bus.scsi.cdrom {
                cd = Activity(present: drive.media != nil, read: drive.bytesRead, written: 0)
                cdHeld = drive.removalPrevented
            }
            disksClean = machine.bus.scsi.targets.compactMap { $0 }.allSatisfy { $0.canEject }
        }
    }

    /// Mutated only by the emulation thread while it runs; `perform` is the way in.
    private(set) var machine: Quadra700
    private let limit: UInt64?
    private let lock = NSLock()
    private var running = true
    /// The emulation thread exists and will drain `inputs`.
    private var active = false
    /// Run as fast as the host allows instead of at the emulated rate. Guest clocks and
    /// timers then run fast too, and sound is dropped.
    private var turbo: Bool
    private let worker = DispatchGroup()
    private var inputs: [Input] = []
    private var audioChunks: [[Float]] = []
    private var video: PackedFramebuffer?
    private var status = (instructions: UInt64(0), pc: UInt32(0))
    private var drives = Drives()
    /// Set by the emulation thread when it stops; `machine` is then safe to read.
    private var finishReason: String?
    private(set) var recent: [UInt32] = []

    init(machine: Quadra700, limit: UInt64?, turbo: Bool) {
        self.machine = machine
        self.limit = limit
        self.turbo = turbo
        drives = Drives(machine)
    }

    var isTurbo: Bool {
        get { lock.withLock { turbo } }
        set { lock.withLock { turbo = newValue } }
    }

    var isActive: Bool { lock.withLock { active } }

    func start() {
        lock.withLock { running = true; active = true; finishReason = nil }
        worker.enter()
        let thread = Thread { [self] in
            defer { worker.leave() }
            run()
        }
        thread.qualityOfService = .userInteractive
        thread.name = "Quadra 700 emulation"
        thread.start()
    }

    func stopAndWait() -> Bool {
        lock.withLock { running = false }
        return worker.wait(timeout: .now() + 5) == .success
    }
    func send(_ input: Input) { lock.withLock { inputs.append(input) } }

    /// Runs `body` on the machine: between instructions on the emulation thread, or at
    /// once when the machine has stopped.
    func perform(_ body: @escaping @Sendable (inout Quadra700) -> Void) {
        lock.lock()
        if active {
            inputs.append(.command(body))
            lock.unlock()
        } else {
            lock.unlock()
            body(&machine)
            let now = Drives(machine)
            lock.withLock { drives = now }
        }
    }

    /// Everything produced since the last call; `reason` is non-nil once execution stopped.
    func collect() -> (audio: [[Float]], video: PackedFramebuffer?, instructions: UInt64, pc: UInt32, drives: Drives, reason: String?) {
        lock.withLock {
            defer { audioChunks.removeAll(keepingCapacity: true); video = nil }
            return (audioChunks, video, status.instructions, status.pc, drives, finishReason)
        }
    }

    private func apply(_ pending: [Input]) -> Bool {
        var commanded = false
        for input in pending {
            switch input {
            case .key(let code, let down): machine.bus.adb.key(code, down: down)
            case .mouse(let dx, let dy, let down): machine.bus.adb.mouse(dx: dx, dy: dy, down: down)
            case .release: machine.bus.adb.releaseInput()
            case .command(let body):
                body(&machine)
                commanded = true
            }
        }
        return commanded
    }

    private func run() {
        let rate = Double(Quadra700.instructionsPerSecond)
        var clockOrigin = ProcessInfo.processInfo.systemUptime
        var instructionOrigin = machine.executedInstructions
        var reason = "stopped"
        var wasTurbo = false
        var lastTurboFrame = 0.0
        do {
            while true {
                let state: (inputs: [Input], turbo: Bool)? = lock.withLock {
                    guard running else { return nil }
                    defer { inputs.removeAll(keepingCapacity: true) }
                    return (inputs, turbo)
                }
                guard let state else { break }
                if apply(state.inputs) {
                    // A reset may have moved the instruction count back.
                    let now = Drives(machine)
                    lock.withLock { drives = now }
                    instructionOrigin = machine.executedInstructions
                    clockOrigin = ProcessInfo.processInfo.systemUptime
                }
                let now = ProcessInfo.processInfo.systemUptime
                if state.turbo || wasTurbo {
                    // Unpaced: restart the pacing clock here, for when turbo ends.
                    instructionOrigin = machine.executedInstructions
                    clockOrigin = now
                    wasTurbo = state.turbo
                }
                var target = instructionOrigin + UInt64(max(0, now - clockOrigin) * rate)
                // Do not accumulate unbounded catch-up work after a host pause or debugger stop.
                if target > machine.executedInstructions + 600_000 {
                    target = machine.executedInstructions + 600_000
                    instructionOrigin = target
                    clockOrigin = now
                }
                if let limit, machine.executedInstructions >= limit { reason = "instruction limit reached"; break }
                // Run whole slices only. Once caught up, sleep until the next slice is due
                // instead of executing the handful of instructions that have just become due.
                let untilAudio = Quadra700.instructionsPerFrame - machine.executedInstructions % Quadra700.instructionsPerFrame
                let count = min(20_000, untilAudio, (limit ?? .max) - machine.executedInstructions)
                if !state.turbo && machine.executedInstructions + count > target {
                    Thread.sleep(forTimeInterval: min(0.002, Double(machine.executedInstructions + count - target) / rate))
                    continue
                }
                recent.append(machine.cpu.programCounter)
                if recent.count > 24 { recent.removeFirst() }
                try machine.run(instructions: Int(count))
                if machine.cpu.isStopped && machine.cpu.statusRegister & 0x0700 == 0x0700 {
                    let disks = machine.bus.scsi.targets.compactMap { $0 }
                    if disks.allSatisfy({ $0.canEject }) {
                        for disk in disks { try disk.eject() }
                        reason = "CPU stopped; disk images closed"
                    } else {
                        reason = "CPU stopped; disk unmount not verified"
                    }
                    break
                }
                let frameEnd = machine.executedInstructions % Quadra700.instructionsPerFrame == 0
                var audio = frameEnd ? machine.bus.easc.drainSpeakerAudio() : []
                // Capture pixels, palette and mode together at the guest frame boundary.
                // Copy only the scanout range, never retain the machine's entire COW VRAM.
                // In turbo, guest frames outnumber host frames: show one per 1/60 s and
                // drop the sound, which would arrive faster than it can be played.
                var capture = frameEnd
                if state.turbo && frameEnd {
                    audio = []
                    capture = now - lastTurboFrame >= 1.0 / 60
                    if capture { lastTurboFrame = now }
                }
                let frame = capture ? PackedFramebuffer(machine.bus.video) : nil
                let driveStatus = frameEnd ? Drives(machine) : nil
                lock.withLock {
                    // Bounded if the main thread stalls; ClassicAudio drops excess anyway.
                    if !audio.isEmpty && audioChunks.count < 16 { audioChunks.append(audio) }
                    if let frame { video = frame }
                    if let driveStatus { drives = driveStatus }
                    status = (machine.executedInstructions, machine.cpu.programCounter)
                }
            }
        } catch {
            reason = "halted: \(error)"
        }
        let audio = machine.bus.easc.drainSpeakerAudio()
        // Commands that arrived while stopping still take effect.
        let leftover: [Input] = lock.withLock {
            active = false
            defer { inputs.removeAll() }
            return inputs
        }
        _ = apply(leftover)
        let driveStatus = Drives(machine)
        lock.withLock {
            if !audio.isEmpty { audioChunks.append(audio) }
            video = PackedFramebuffer(machine.bus.video)
            status = (machine.executedInstructions, machine.cpu.programCounter)
            drives = driveStatus
            finishReason = reason
        }
    }
}

/// Live Quadra 700 window. Emulation runs on `QuadraEmulator`'s thread; this class presents
/// its frames and audio, names the disks in the title bar and shows drive activity lights
/// beside it, as the MacMiga and C64 emulators do. Instruction counts, speed and the
/// program counter go to `StatusLog`, not the title. Menus and media are in QuadraMedia.swift.
@MainActor
final class QuadraDisplay: NSObject, NSApplicationDelegate, NSWindowDelegate {
    /// What is in each drive, by the name shown to the user.
    struct Media {
        var boot: URL?
        var second: URL?
        /// One for each floppy drive.
        var floppies = [URL?](repeating: nil, count: FloppyPort.driveCount)
        var cd: String?
    }

    let emulator: QuadraEmulator
    private let snapshot: String?
    private var timer: Timer?
    private let audio = ClassicAudio(sampleRate: Double(EASC.sampleRate), channels: 2)
    let imageView = PixelView()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
    let log = StatusLog()
    var media: Media
    var drives = QuadraEmulator.Drives()
    /// The emulator's status has shown the disk that the host put in; until then a
    /// status without it is only out of date, not an eject by Mac OS.
    var floppySeen = [Bool](repeating: true, count: FloppyPort.driveCount), cdSeen = true
    /// Why execution ended; nil while the machine runs.
    private(set) var stopped: String?
    private var checkingQuit = false
    let turboItem = NSMenuItem(title: "Turbo", action: #selector(toggleTurbo), keyEquivalent: "t")
    let speedItem = NSMenuItem(title: "Show Speed", action: #selector(toggleSpeed), keyEquivalent: "")
    let discMenu = NSMenu(title: "Insert CD-ROM Disc")
    /// Submenus of images used before, with the UserDefaults key that holds their paths
    /// and, for floppy disks, the drive the submenu inserts into.
    let recentMenus: [(key: String, drive: Int, menu: NSMenu)] =
        (0..<FloppyPort.driveCount).map { ("RecentFloppyDisks", $0, NSMenu(title: "Recent Disks")) }
        + [("RecentCDImages", 0, NSMenu(title: "Recent CD-ROM Images")), ("RecentHardDisks", 0, NSMenu(title: "Recent Hard Disks"))]
    private var showSpeed = UserDefaults.standard.bool(forKey: "ShowSpeed")
    private var nextStatus = 0.0, nextLogLine = 0.0
    private var lastStatus = (time: 0.0, instructions: UInt64(0))
    private var speed = 0.0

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

    init(machine: Quadra700, limit: Int, snapshot: String?, turbo: Bool = false, media: Media = Media()) {
        emulator = QuadraEmulator(machine: machine, limit: limit == 0 ? nil : UInt64(limit), turbo: turbo)
        self.snapshot = snapshot
        self.media = media
        super.init()
    }

    func run() {
        let app = NSApplication.shared
        app.delegate = self
        app.setActivationPolicy(.regular)
        buildMenu()
        let emulator = emulator
        imageView.desktopTransfer = emulator.machine.bus.scsi.targets[0]?.desktopTransfer
        imageView.onKey = { code, down in emulator.send(.key(code, down)) }
        imageView.onMouse = { dx, dy, down in emulator.send(.mouse(dx, dy, down)) }
        imageView.onRelease = { emulator.send(.release) }
        imageView.onCaptureChange = { [weak self] in self?.updateTitle() }
        window.contentView = imageView
        imageView.setAccessibilityElement(true)
        imageView.setAccessibilityRole(.image)
        imageView.setAccessibilityLabel("Quadra display — click to capture mouse; Escape releases")
        window.acceptsMouseMovedEvents = true
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        addTitlebarAccessories()
        drives = emulator.collect().drives
        updateTitle()
        updateLights()
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(imageView)
        app.activate(ignoringOtherApps: true)
        log.write("Session started. Startup disk: \(media.boot?.path ?? "none")\(emulator.isTurbo ? "; turbo" : "")")
        do { try audio.start() } catch { log.write("Audio unavailable: \(error)") }
        emulator.start()
        // Collects audio a frame at a time (16.7 ms) and presents at most 60 frames a second.
        timer = Timer(timeInterval: 1.0 / 120, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(timer!, forMode: .common)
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

    /// Names the disks in the drives, like the other emulators' windows; no counters.
    func updateTitle() {
        var parts = ["Quadra 700"]
        if let boot = media.boot { parts.append("HD: " + boot.lastPathComponent) }
        if let second = media.second { parts.append("HD2: " + second.lastPathComponent) }
        if drives.hasFloppyDrive {
            for (drive, floppy) in media.floppies.enumerated() { parts.append("FD\(drive + 1): " + (floppy?.lastPathComponent ?? "empty")) }
        }
        parts.append("CD: " + (media.cd ?? "empty"))
        if emulator.isTurbo { parts.append("Turbo") }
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
        let output = emulator.collect()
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
                             hex(output.pc), emulator.isTurbo ? "  turbo" : ""))
        }
    }

    /// Mac OS ejected a disk (dragged to the Trash, Put Away, Eject Disk): the drive is empty.
    private func noticeEjects() {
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
        if frame.width > 0 && frame.height > 0 && window.contentAspectRatio != size {
            window.contentAspectRatio = size
            window.setContentSize(size)
        }
        imageView.present(frame)
    }

    /// Called once the emulation thread has stopped, so `emulator.machine` is no longer mutated.
    private func finish(_ reason: String) {
        imageView.releaseInput()
        stopped = reason
        audio.finish()
        let machine = emulator.machine
        let lines = ["Quadra 700 \(reason)",
                     "PC=\(hex(machine.cpu.programCounter)) SR=\(hex(UInt32(machine.cpu.statusRegister))) instructions=\(machine.executedInstructions)",
                     "D: " + (0..<8).map { hex(machine.cpu[data: $0]) }.joined(separator: " "),
                     "A: " + (0..<8).map { hex(machine.cpu[address: $0]) }.joined(separator: " "),
                     "Recent PCs: \(emulator.recent.map(hex).joined(separator: " "))"]
        for line in lines {
            print(line)
            log.write(line)
        }
        if let snapshot { try? saveQuadraScreen(machine.bus.video, to: snapshot) }
        fflush(stdout)
        speedLabel.stringValue = ""
        updateTitle()
        guard reason.hasPrefix("halted") else { return }
        // The title no longer carries the reason, so say it.
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "The Quadra 700 halted"
        alert.informativeText = "\(reason.dropFirst("halted: ".count))\n\nPC $\(hex(machine.cpu.programCounter)) after \(machine.executedInstructions) instructions. The registers are in the log. Disk images stay open until you quit or restart the Macintosh."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Show Log")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertSecondButtonReturn { self?.showLog() }
        }
    }

    /// Runs the machine again after a halt or shutdown; `emulator.perform` has reset it.
    func resumeIfStopped() {
        guard stopped != nil, !emulator.isActive else { return }
        stopped = nil
        lastStatus = (0, 0)
        emulator.start()
        updateTitle()
    }

    @objc func toggleTurbo() {
        emulator.isTurbo.toggle()
        turboItem.state = emulator.isTurbo ? .on : .off
        log.write("Turbo \(emulator.isTurbo ? "on" : "off")")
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
    private func prepareToQuit() -> Bool {
        guard !checkingQuit else { return false }
        checkingQuit = true
        defer { checkingQuit = false }
        imageView.releaseInput()
        let wasRunning = emulator.isActive
        guard emulator.stopAndWait() else {
            let alert = NSAlert()
            alert.messageText = "Waiting for disk I/O to finish"
            alert.informativeText = "The emulator has not stopped yet. The image remains open; try quitting again once I/O completes."
            alert.runModal()
            return false
        }
        let machine = emulator.machine
        let disks = machine.bus.scsi.targets.compactMap { $0 }
        let floppyMounted = machine.bus.floppies.contains { $0.heldByGuest && $0.disk?.locked == false }
        var force = false
        if !disks.allSatisfy({ $0.canEject }) || floppyMounted {
            let alert = NSAlert()
            alert.messageText = "Shut down the emulated Mac first"
            alert.informativeText = "A writable disk is still mounted, dirty, or its unmount state cannot be verified. Choose Shut Down inside the guest, then quit. Quitting anyway can lose data or corrupt the disk."
            alert.addButton(withTitle: "Return to Mac")
            alert.addButton(withTitle: "Quit Anyway (Unsafe)")
            guard alert.runModal() == .alertSecondButtonReturn else {
                if wasRunning { emulator.start() }
                return false
            }
            force = true
        }
        do {
            for disk in disks { try disk.eject(force: force) }
            // The machine is stopped, so this runs here: closes the floppy and CD images.
            emulator.perform { machine in
                for drive in machine.bus.floppies.indices { machine.bus.floppies[drive].eject() }
                machine.bus.scsi.cdrom?.eject()
            }
            timer?.invalidate()
            timer = nil
            log.write("Session ended\(force ? " without a guest shutdown" : "").")
            return true
        } catch {
            // Do not resume after a partially successful multi-disk close.
            let alert = NSAlert()
            alert.messageText = "Unable to close disk image"
            alert.informativeText = "The emulator remains stopped. \(error)"
            alert.runModal()
            return false
        }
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
