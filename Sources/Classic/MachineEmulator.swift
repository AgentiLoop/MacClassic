import Foundation
import MacClassicCore

/// What the window's emulation thread needs from a machine, on top of its media. Guest
/// time is counted in the machine's own units: instructions of the stock processor on the
/// Quadra 700, whose CPU core has no cycle counts, and CPU clocks on the Macintosh Classic.
protocol EmulatedMachine: MediaMachine, SendableMetatype {
    static var displayName: String { get }
    static var unitsPerSecond: Double { get }
    static var unitsPerFrame: UInt64 { get }
    /// About a millisecond: how much runs between looks at the clock and the input queue.
    static var unitsPerSlice: UInt64 { get }
    static var audioSampleRate: Double { get }
    static var audioChannels: Int { get }
    var elapsedUnits: UInt64 { get }
    var executedInstructions: UInt64 { get }
    var programCounter: UInt32 { get }
    /// The CPU has stopped with every interrupt masked, as Shut Down leaves it.
    var isPoweredDown: Bool { get }
    var parameterRAM: [UInt8] { get set }
    /// Runs the machine for `units`, give or take an instruction.
    mutating func advance(units: UInt64) throws
    /// The sound made since the last call, interleaved by channel.
    mutating func drainAudio() -> [Float]
    func framebuffer() -> PackedFramebuffer
    mutating func key(_ code: UInt8, down: Bool)
    mutating func mouse(dx: Int, dy: Int, down: Bool)
    mutating func releaseInput()
    /// The registers, for the log when execution halts.
    var registerLines: [String] { get }
    func saveScreen(to path: String) throws
}

extension Quadra700: EmulatedMachine {
    static var displayName: String { "Quadra 700" }
    static var unitsPerSecond: Double { Double(instructionsPerSecond) }
    static var unitsPerFrame: UInt64 { instructionsPerFrame }
    static var unitsPerSlice: UInt64 { 20_000 }
    static var audioSampleRate: Double { Double(EASC.sampleRate) }
    static var audioChannels: Int { 2 }
    var elapsedUnits: UInt64 { executedInstructions / UInt64(processor.speedMultiplier) }
    var programCounter: UInt32 { cpu.programCounter }
    var isPoweredDown: Bool { bus.powerOffRequested || (cpu.isStopped && cpu.statusRegister & 0x0700 == 0x0700) }
    mutating func advance(units: UInt64) throws { try run(instructions: Int(units) * processor.speedMultiplier) }
    mutating func drainAudio() -> [Float] { bus.easc.drainSpeakerAudio() }
    func framebuffer() -> PackedFramebuffer { PackedFramebuffer(bus.video) }
    mutating func key(_ code: UInt8, down: Bool) { bus.adb.key(code, down: down) }
    mutating func mouse(dx: Int, dy: Int, down: Bool) { bus.adb.mouse(dx: dx, dy: dy, down: down) }
    mutating func releaseInput() { bus.adb.releaseInput() }
    var registerLines: [String] {
        ["PC=\(hex(cpu.programCounter)) SR=\(hex(UInt32(cpu.statusRegister))) instructions=\(executedInstructions)",
         "D: " + (0..<8).map { hex(cpu[data: $0]) }.joined(separator: " "),
         "A: " + (0..<8).map { hex(cpu[address: $0]) }.joined(separator: " ")]
    }
    func saveScreen(to path: String) throws { try saveQuadraScreen(bus.video, to: path) }
}

extension MacintoshClassic: EmulatedMachine {
    static var displayName: String { "Macintosh Classic" }
    static var unitsPerSecond: Double { 7_833_600 }
    static var unitsPerFrame: UInt64 { UInt64(clocksPerFrame) }
    static var unitsPerSlice: UInt64 { 7_800 }
    static var audioChannels: Int { 1 }
    var elapsedUnits: UInt64 { elapsedClocks }
    var programCounter: UInt32 { cpu.programCounter }
    var isPoweredDown: Bool { cpu.isStopped && cpu.statusRegister & 0x0700 == 0x0700 }
    mutating func advance(units: UInt64) throws {
        let end = elapsedClocks + units
        while elapsedClocks < end {
            try step()
            if isPoweredDown { return }
        }
    }
    func framebuffer() -> PackedFramebuffer { bus.packedFramebuffer() }
    mutating func key(_ code: UInt8, down: Bool) { bus.adb.key(code, down: down) }
    mutating func mouse(dx: Int, dy: Int, down: Bool) { bus.adb.mouse(dx: dx, dy: dy, down: down) }
    mutating func releaseInput() { bus.adb.releaseInput() }
    var registerLines: [String] {
        ["PC=\(hex(cpu.programCounter)) SSP=\(hex(cpu.supervisorStackPointer)) SR=\(hex(UInt32(cpu.statusRegister))) instructions=\(executedInstructions) clocks=\(elapsedClocks)",
         "D: " + (0..<8).map { hex(cpu[data: $0]) }.joined(separator: " "),
         "A: " + (0..<8).map { hex(cpu[address: $0]) }.joined(separator: " ")]
    }
    func saveScreen(to path: String) throws { try saveClassicScreen(bus, to: path) }
}

extension MacintoshClassicII: EmulatedMachine {
    static var displayName: String { "Macintosh Classic II" }
    static var unitsPerSecond: Double { Double(instructionsPerSecond) }
    static var unitsPerFrame: UInt64 { instructionsPerFrame }
    static var unitsPerSlice: UInt64 { 2_400 }
    static var audioChannels: Int { 1 }
    var elapsedUnits: UInt64 { executedInstructions }
    var programCounter: UInt32 { cpu.programCounter }
    var isPoweredDown: Bool { bus.egret.powerOffRequested || (cpu.isStopped && cpu.statusRegister & 0x0700 == 0x0700) }
    mutating func advance(units: UInt64) throws {
        for _ in 0..<units {
            try step()
            if bus.egret.powerOffRequested { return }
        }
    }
    mutating func drainAudio() -> [Float] { bus.sound.drain() }
    func framebuffer() -> PackedFramebuffer { bus.packedFramebuffer() }
    mutating func key(_ code: UInt8, down: Bool) { bus.egret.devices.key(code, down: down) }
    mutating func mouse(dx: Int, dy: Int, down: Bool) { bus.egret.devices.mouse(dx: dx, dy: dy, down: down) }
    mutating func releaseInput() { bus.egret.devices.releaseInput() }
    var registerLines: [String] {
        ["PC=\(hex(cpu.programCounter)) SR=\(hex(UInt32(cpu.statusRegister))) instructions=\(executedInstructions)",
         "D: " + (0..<8).map { hex(cpu[data: $0]) }.joined(separator: " "),
         "A: " + (0..<8).map { hex(cpu[address: $0]) }.joined(separator: " "),
         "TC=\(hex(cpu.translationControlRegister)) CRP=\(String(format: "%016llX", cpu.cpuRootPointer)) TT0=\(hex(cpu.transparentTranslationRegister0)) TT1=\(hex(cpu.transparentTranslationRegister1)) VBR=\(hex(cpu.vectorBaseRegister))"]
    }
    func saveScreen(to path: String) throws { try saveClassicIIScreen(bus, to: path) }
}

/// What the drives hold and how much they have moved, for the title and drive lights.
struct DriveStatus: Equatable {
    struct Activity: Equatable {
        var present = false
        var read = 0
        var written = 0
    }
    var boot = Activity(), second = Activity(), cd = Activity()
    var cdImagePath: String?
    /// One for each floppy drive.
    var floppies = [Activity](repeating: Activity(), count: FloppyPort.driveCount)
    var hasFloppyDrive = false
    /// Mac OS has the floppy in that drive mounted, or the CD locked in.
    var floppyHeld = [Bool](repeating: false, count: FloppyPort.driveCount), cdHeld = false
    /// No writable hard disk is mounted or dirty, as far as its volume flags say.
    var disksClean = true

    init() {}
    init<Machine: MediaMachine>(_ machine: Machine) {
        func disk(_ id: Int) -> Activity {
            guard let disk = machine.hardDisk(id: id) else { return Activity() }
            return Activity(present: true, read: disk.bytesRead, written: disk.bytesWritten)
        }
        boot = disk(0)
        second = disk(1)
        let drives = machine.floppyDrives
        floppies = drives.map { Activity(present: $0.disk != nil, read: $0.sectorsRead, written: $0.sectorsWritten) }
        hasFloppyDrive = machine.hasFloppyDrive
        floppyHeld = drives.map(\.heldByGuest)
        if let drive = machine.cdromDrive {
            cd = Activity(present: drive.media != nil, read: drive.bytesRead, written: 0)
            if let media = drive.media, media.deviceBlockSize == nil { cdImagePath = media.url.path }
            cdHeld = drive.removalPrevented
        }
        disksClean = machine.hardDisks.allSatisfy { $0.canEject }
    }
}

enum EmulatorInput: Sendable {
    case key(UInt8, Bool), mouse(Int, Int, Bool), release
    /// A change of media or a restart, made between instructions.
    case media(MediaCommand)
}

/// Everything an emulator produced since it was last asked.
struct EmulatorOutput {
    var audio: [[Float]]
    var video: PackedFramebuffer?
    var instructions: UInt64
    var pc: UInt32
    var drives: DriveStatus
    /// Non-nil once execution has stopped.
    var reason: String?
}

/// A running machine as the window sees it, whichever machine it is.
protocol MachineEngine: AnyObject {
    var machineName: String { get }
    var audioSampleRate: Double { get }
    var audioChannels: Int { get }
    var isTurbo: Bool { get set }
    /// The emulation thread exists.
    var isActive: Bool { get }
    func start()
    func stopAndWait() -> Bool
    func send(_ input: EmulatorInput)
    /// Changes the machine's media between instructions, or at once when it has stopped.
    func apply(_ command: MediaCommand)
    /// Moves the disks of another machine, which has stopped for good, into this one
    /// before it first runs.
    func takeMedia(from other: any MediaMachine)
    func collect() -> EmulatorOutput
    /// The machine's drives. Read only while the machine is stopped.
    var media: any MediaMachine { get }
    /// The registers and recent program counters. Read only while the machine is stopped.
    var stopReport: [String] { get }
    func saveScreen(to path: String) throws
}

/// Runs a machine on its own thread at its emulated rate, so that drawing, AppKit events
/// and audio scheduling on the main thread neither slow the CPU nor wait behind it. The
/// main thread only exchanges input, frames, audio and status through `lock`.
final class MachineEmulator<Machine: EmulatedMachine>: MachineEngine, @unchecked Sendable {
    /// Mutated only by the emulation thread while it runs; `apply` is the way in.
    private(set) var machine: Machine
    private let limit: UInt64?
    private let lock = NSLock()
    private var running = true
    private var active = false
    /// Run as fast as the host allows instead of at the emulated rate. Guest clocks and
    /// timers then run fast too, and sound is dropped.
    private var turbo: Bool
    private let worker = DispatchGroup()
    private var inputs: [EmulatorInput] = []
    private var audioChunks: [[Float]] = []
    private var video: PackedFramebuffer?
    private var status = (instructions: UInt64(0), pc: UInt32(0))
    private var drives = DriveStatus()
    /// Set by the emulation thread when it stops; `machine` is then safe to read.
    private var finishReason: String?
    private var recent: [UInt32] = []

    init(machine: Machine, limit: UInt64?, turbo: Bool) {
        self.machine = machine
        self.limit = limit
        self.turbo = turbo
        if let saved = UserDefaults.standard.data(forKey: "PRAM.\(Machine.displayName)"), saved.count == 256 {
            self.machine.parameterRAM = Array(saved)
        }
        drives = DriveStatus(machine)
    }

    var machineName: String { Machine.displayName }
    var audioSampleRate: Double { Machine.audioSampleRate }
    var audioChannels: Int { Machine.audioChannels }
    var media: any MediaMachine { machine }
    var stopReport: [String] { machine.registerLines + ["Recent PCs: \(recent.map(hex).joined(separator: " "))"] }
    func saveScreen(to path: String) throws { try machine.saveScreen(to: path) }

    var isTurbo: Bool {
        get { lock.withLock { turbo } }
        set { lock.withLock { turbo = newValue } }
    }

    var isActive: Bool { lock.withLock { active } }

    func start() {
        lock.withLock { running = true; active = true; finishReason = nil }
        worker.enter()
        let name = "\(Machine.displayName) emulation"
        let thread = Thread { [self] in
            defer { worker.leave() }
            run()
        }
        thread.qualityOfService = .userInteractive
        thread.name = name
        thread.start()
    }

    func stopAndWait() -> Bool {
        lock.withLock { running = false }
        return worker.wait(timeout: .now() + 5) == .success
    }

    func send(_ input: EmulatorInput) { lock.withLock { inputs.append(input) } }

    func apply(_ command: MediaCommand) {
        lock.lock()
        if active {
            inputs.append(.media(command))
            lock.unlock()
        } else {
            lock.unlock()
            machine.apply(command)
            let now = DriveStatus(machine)
            lock.withLock { drives = now }
        }
    }

    func takeMedia(from other: any MediaMachine) {
        if let previous = other as? any EmulatedMachine {
            machine.parameterRAM = previous.parameterRAM
        }
        machine.takeMedia(from: other)
        drives = DriveStatus(machine)
    }

    func collect() -> EmulatorOutput {
        lock.withLock {
            defer { audioChunks.removeAll(keepingCapacity: true); video = nil }
            return EmulatorOutput(audio: audioChunks, video: video, instructions: status.instructions, pc: status.pc,
                                  drives: drives, reason: finishReason)
        }
    }

    /// True when media changed or the machine was restarted.
    private func handle(_ pending: [EmulatorInput]) -> Bool {
        var changed = false
        for input in pending {
            switch input {
            case .key(let code, let down): machine.key(code, down: down)
            case .mouse(let dx, let dy, let down): machine.mouse(dx: dx, dy: dy, down: down)
            case .release: machine.releaseInput()
            case .media(let command):
                machine.apply(command)
                changed = true
            }
        }
        return changed
    }

    private func run() {
        let rate = Machine.unitsPerSecond, frame = Machine.unitsPerFrame
        var clockOrigin = ProcessInfo.processInfo.systemUptime
        var unitOrigin = machine.elapsedUnits
        var reason = "stopped"
        var wasTurbo = false
        var lastTurboFrame = 0.0
        do {
            while true {
                let state: (inputs: [EmulatorInput], turbo: Bool)? = lock.withLock {
                    guard running else { return nil }
                    defer { inputs.removeAll(keepingCapacity: true) }
                    return (inputs, turbo)
                }
                guard let state else { break }
                if handle(state.inputs) {
                    // A restart moves the machine's own count back to zero.
                    let now = DriveStatus(machine)
                    lock.withLock { drives = now }
                    unitOrigin = machine.elapsedUnits
                    clockOrigin = ProcessInfo.processInfo.systemUptime
                }
                let now = ProcessInfo.processInfo.systemUptime
                if state.turbo || wasTurbo {
                    // Unpaced: restart the pacing clock here, for when turbo ends.
                    unitOrigin = machine.elapsedUnits
                    clockOrigin = now
                    wasTurbo = state.turbo
                }
                let position = machine.elapsedUnits
                var target = unitOrigin + UInt64(max(0, now - clockOrigin) * rate)
                // Do not accumulate unbounded catch-up work after a host pause or debugger stop.
                let ahead = UInt64(rate * 0.03)
                if target > position + ahead {
                    target = position + ahead
                    unitOrigin = target
                    clockOrigin = now
                }
                if let limit, machine.executedInstructions >= limit { reason = "instruction limit reached"; break }
                // Run whole slices only. Once caught up, sleep until the next slice is due
                // instead of executing the little that has just become due.
                let count = min(Machine.unitsPerSlice, frame - position % frame)
                if !state.turbo && position + count > target {
                    Thread.sleep(forTimeInterval: min(0.002, Double(position + count - target) / rate))
                    continue
                }
                recent.append(machine.programCounter)
                if recent.count > 24 { recent.removeFirst() }
                try machine.advance(units: count)
                if machine.isPoweredDown {
                    let disks = machine.hardDisks
                    if disks.allSatisfy({ $0.canEject }) {
                        for disk in disks { try disk.eject() }
                        reason = "CPU stopped; disk images closed"
                    } else {
                        reason = "CPU stopped; disk unmount not verified"
                    }
                    break
                }
                let frameEnd = machine.elapsedUnits / frame != position / frame
                var audio = frameEnd ? machine.drainAudio() : []
                // Capture pixels, palette and mode together at the guest frame boundary.
                // In turbo, guest frames outnumber host frames: show one per 1/60 s and
                // drop the sound, which would arrive faster than it can be played.
                var capture = frameEnd
                if state.turbo && frameEnd {
                    audio = []
                    capture = now - lastTurboFrame >= 1.0 / 60
                    if capture { lastTurboFrame = now }
                }
                let picture = capture ? machine.framebuffer() : nil
                let driveStatus = frameEnd ? DriveStatus(machine) : nil
                lock.withLock {
                    // Bounded if the main thread stalls; ClassicAudio drops excess anyway.
                    if !audio.isEmpty && audioChunks.count < 16 { audioChunks.append(audio) }
                    if let picture { video = picture }
                    if let driveStatus { drives = driveStatus }
                    status = (machine.executedInstructions, machine.programCounter)
                }
            }
        } catch {
            reason = "halted: \(error)"
        }
        let audio = machine.drainAudio()
        // Keep ownership until final state is published. Commands arriving during
        // scanout or PRAM saving must also be handled before exposing an idle machine.
        while true {
            let leftover: [EmulatorInput] = lock.withLock {
                defer { inputs.removeAll() }
                return inputs
            }
            _ = handle(leftover)
            let driveStatus = DriveStatus(machine)
            let picture = machine.framebuffer()
            UserDefaults.standard.set(Data(machine.parameterRAM), forKey: "PRAM.\(Machine.displayName)")
            let finished = lock.withLock {
                guard inputs.isEmpty else { return false }
                if !audio.isEmpty { audioChunks.append(audio) }
                video = picture
                status = (machine.executedInstructions, machine.programCounter)
                drives = driveStatus
                finishReason = reason
                active = false
                return true
            }
            if finished { return }
        }
    }
}
