import AppKit
import MacClassicCore

/// Scales the guest frame with nearest-neighbour sampling so 1-bit pixels stay sharp.
@MainActor
private final class PixelView: MetalScreenView {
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

}

/// Runs a Quadra 700 on its own thread at the emulated rate, so that drawing, AppKit
/// events and audio scheduling on the main thread neither slow the CPU nor wait behind it.
/// The main thread only exchanges input, frames, audio and status through `lock`.
private final class QuadraEmulator: @unchecked Sendable {
    enum Input { case key(UInt8, Bool), mouse(Int, Int, Bool), release }

    /// Mutated only by the emulation thread until `finished` is set.
    private(set) var machine: Quadra700
    private let limit: UInt64?
    private let lock = NSLock()
    private var running = true
    /// Run as fast as the host allows instead of at the emulated rate. Guest clocks and
    /// timers then run fast too, and sound is dropped.
    private var turbo: Bool
    private let worker = DispatchGroup()
    private var inputs: [Input] = []
    private var audioChunks: [[Float]] = []
    private var video: PackedFramebuffer?
    private var status = (instructions: UInt64(0), pc: UInt32(0))
    /// Set by the emulation thread when it stops; `machine` is then safe to read.
    private var finishReason: String?
    private(set) var recent: [UInt32] = []

    init(machine: Quadra700, limit: UInt64?, turbo: Bool) {
        self.machine = machine
        self.limit = limit
        self.turbo = turbo
    }

    var isTurbo: Bool {
        get { lock.withLock { turbo } }
        set { lock.withLock { turbo = newValue } }
    }

    func start() {
        lock.withLock { running = true; finishReason = nil }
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

    /// Everything produced since the last call; `reason` is non-nil once execution stopped.
    func collect() -> (audio: [[Float]], video: PackedFramebuffer?, instructions: UInt64, pc: UInt32, reason: String?) {
        lock.withLock {
            defer { audioChunks.removeAll(keepingCapacity: true); video = nil }
            return (audioChunks, video, status.instructions, status.pc, finishReason)
        }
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
                let pending = state.inputs
                for input in pending {
                    switch input {
                    case .key(let code, let down): machine.bus.adb.key(code, down: down)
                    case .mouse(let dx, let dy, let down): machine.bus.adb.mouse(dx: dx, dy: dy, down: down)
                    case .release: machine.bus.adb.releaseInput()
                    }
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
                lock.withLock {
                    // Bounded if the main thread stalls; ClassicAudio drops excess anyway.
                    if !audio.isEmpty && audioChunks.count < 16 { audioChunks.append(audio) }
                    if let frame { video = frame }
                    status = (machine.executedInstructions, machine.cpu.programCounter)
                }
            }
        } catch {
            reason = "halted: \(error)"
        }
        let audio = machine.bus.easc.drainSpeakerAudio()
        lock.withLock {
            if !audio.isEmpty { audioChunks.append(audio) }
            video = PackedFramebuffer(machine.bus.video)
            status = (machine.executedInstructions, machine.cpu.programCounter)
            finishReason = reason
        }
    }
}

/// Live Quadra 700 window. Emulation runs on `QuadraEmulator`'s thread; this class presents
/// its frames and audio. When execution stops (halt or limit) the last frame stays visible
/// and the title shows why.
@MainActor
final class QuadraDisplay: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let emulator: QuadraEmulator
    private let snapshot: String?
    private let unlimited: Bool
    private var timer: Timer?
    private let audio = ClassicAudio(sampleRate: Double(EASC.sampleRate), channels: 2)
    private let imageView = PixelView()
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
    private var nextTitle = 0.0
    private var checkingQuit = false
    private let turboItem = NSMenuItem(title: "Turbo", action: #selector(toggleTurbo), keyEquivalent: "t")
    private var lastStatus = (time: 0.0, instructions: UInt64(0))

    init(machine: Quadra700, limit: Int, snapshot: String?, turbo: Bool = false) {
        emulator = QuadraEmulator(machine: machine, limit: limit == 0 ? nil : UInt64(limit), turbo: turbo)
        unlimited = limit == 0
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
        // Control-Command-T, so that Command-T still reaches the guest.
        let machineItem = NSMenuItem(), machineMenu = NSMenu(title: "Machine")
        turboItem.keyEquivalentModifierMask = [.control, .command]
        turboItem.target = self
        turboItem.state = emulator.isTurbo ? .on : .off
        machineMenu.addItem(turboItem)
        machineItem.submenu = machineMenu
        menu.addItem(machineItem)
        app.mainMenu = menu
        let emulator = emulator
        imageView.desktopTransfer = emulator.machine.bus.scsi.targets[0]?.desktopTransfer
        imageView.onKey = { code, down in emulator.send(.key(code, down)) }
        imageView.onMouse = { dx, dy, down in emulator.send(.mouse(dx, dy, down)) }
        imageView.onRelease = { emulator.send(.release) }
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
        emulator.start()
        // Collects audio a frame at a time (16.7 ms) and presents at most 60 frames a second.
        timer = Timer(timeInterval: 1.0 / 120, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(timer!, forMode: .common)
        app.run()
    }

    @objc private func toggleTurbo() {
        emulator.isTurbo.toggle()
        turboItem.state = emulator.isTurbo ? .on : .off
        nextTitle = 0
    }

    @objc private func tick() {
        guard !checkingQuit else { return }
        let output = emulator.collect()
        imageView.collectTransferStatus()
        for chunk in output.audio { audio.enqueue(chunk) }
        if let video = output.video { refresh(video) }
        if let reason = output.reason { return finish(reason) }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextTitle {
            nextTitle = now + 1
            // The speed over the last second, in millions of instructions a second.
            let elapsed = now - lastStatus.time
            let speed = lastStatus.time > 0 && elapsed > 0 && output.instructions >= lastStatus.instructions
                ? String(format: ", %.1f MIPS", Double(output.instructions - lastStatus.instructions) / elapsed / 1e6) : ""
            lastStatus = (now, output.instructions)
            window.title = "Quadra 700 — \(output.instructions / 1_000_000)M instructions\(unlimited ? " (unlimited)" : "")\(speed)\(emulator.isTurbo ? ", turbo" : ""), PC $\(hex(output.pc))"
        }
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
        timer?.invalidate()
        timer = nil
        audio.finish()
        let machine = emulator.machine
        window.title = "Quadra 700 — \(reason) at PC $\(hex(machine.cpu.programCounter)) after \(machine.executedInstructions) instructions"
        print("Quadra 700 \(reason)")
        print("PC=\(hex(machine.cpu.programCounter)) SR=\(hex(UInt32(machine.cpu.statusRegister))) instructions=\(machine.executedInstructions)")
        print("D: " + (0..<8).map { hex(machine.cpu[data: $0]) }.joined(separator: " "))
        print("A: " + (0..<8).map { hex(machine.cpu[address: $0]) }.joined(separator: " "))
        print("Recent PCs: \(emulator.recent.map(hex).joined(separator: " "))")
        if let snapshot { try? saveQuadraScreen(machine.bus.video, to: snapshot) }
        fflush(stdout)
    }

    func windowDidResignKey(_ notification: Notification) { imageView.releaseInput() }
    func windowWillClose(_ notification: Notification) { imageView.releaseInput() }
    func applicationWillResignActive(_ notification: Notification) { imageView.releaseInput() }
    private func prepareToQuit() -> Bool {
        guard !checkingQuit else { return false }
        checkingQuit = true
        defer { checkingQuit = false }
        imageView.releaseInput()
        let wasRunning = timer != nil && emulator.collect().reason == nil
        guard emulator.stopAndWait() else {
            let alert = NSAlert()
            alert.messageText = "Waiting for disk I/O to finish"
            alert.informativeText = "The emulator has not stopped yet. The image remains open; try quitting again once I/O completes."
            alert.runModal()
            return false
        }
        let disks = emulator.machine.bus.scsi.targets.compactMap { $0 }
        var force = false
        if !disks.allSatisfy({ $0.canEject }) {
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
            timer?.invalidate()
            timer = nil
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
