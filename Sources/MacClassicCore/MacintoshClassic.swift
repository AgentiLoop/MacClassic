import M68K

public struct MacintoshClassic {
    /// CPU clocks per VIA E clock (MAME: VIA at C7M/10).
    public static let clocksPerVIATick = 10
    /// MAME mac128.cpp raster: 704 pixel clocks per line, two pixels per CPU clock.
    public static let clocksPerScanline = 352
    public static let clocksPerFrame = clocksPerScanline * 370
    public static let verticalBlankClocks = clocksPerScanline * 28
    /// CPU clocks that pass per `step()` while the CPU is stopped.
    public static let stoppedStepClocks = 10

    public private(set) var cpu = MC68000()
    public var bus: MacintoshBus
    public private(set) var elapsedClocks: UInt64 = 0
    public private(set) var executedInstructions: UInt64 = 0
    private var viaClockRemainder = 0
    private var frameClocks = 0
    /// RTC clock output is a 1 Hz square wave at the 7.8336 MHz CPU rate; the seconds
    /// counter, set from the host's clock at power-on, advances on each falling edge.
    public static let clocksPerRTCHalfSecond = 3_916_800
    private var rtcClocks = 0
    private var rtcClockHigh = true
    public var isVerticalBlank: Bool { frameClocks < Self.verticalBlankClocks }
    public static let audioSampleRate = 7_833_600.0 / Double(clocksPerScanline)
    private var audio = [Float](repeating: 0, count: 8192)
    private var audioWrite = 0
    private var audioCount = 0
    private var previousSound: Float = 0
    private var filteredSound: Float = 0

    /// Drain chronological mono PCM; unconsumed headless audio is bounded to 8192 samples.
    public mutating func drainAudio() -> [Float] {
        let start = (audioWrite - audioCount + audio.count) % audio.count
        let samples = (0..<audioCount).map { audio[(start + $0) % audio.count] }
        audioCount = 0
        return samples
    }

    private mutating func sampleAudio(scanline: Int) {
        let level = bus.soundLevel(scanline: scanline)
        // DC blocking (~20 Hz), preserving PB7-generated square waves as well as PCM.
        filteredSound = level - previousSound + 0.9944 * filteredSound
        previousSound = level
        audio[audioWrite] = filteredSound
        audioWrite = (audioWrite + 1) % audio.count
        audioCount = min(audioCount + 1, audio.count)
    }

    public init(rom: [UInt8], videoMode: ClassicVideoMode = .classic) throws {
        bus = try MacintoshBus(rom: rom, videoMode: videoMode)
        try reset()
    }

    /// Reset the machine without erasing RAM. Recreate the CPU so STOP and
    /// diagnostic state cannot leak across an external machine reset.
    public mutating func reset() throws {
        // Choose scanline zero on external reset; establish CA1 before clearing IFR.
        frameClocks = 0
        audioWrite = 0
        audioCount = 0
        previousSound = 0
        filteredSound = 0
        bus.via.setLine(.ca1, high: false)
        rtcClocks = 0
        rtcClockHigh = true
        bus.via.setLine(.ca2, high: rtcClockHigh)
        bus.resetDevices()
        cpu = MC68000()
        try cpu.reset(memory: &bus)
        elapsedClocks = 0
        executedInstructions = 0
        viaClockRemainder = 0
    }

    /// Executes one instruction (or, while stopped, lets `stoppedStepClocks` pass),
    /// advances the devices by the time taken and presents pending interrupts.
    /// The VIA interrupts at level 1 (MAME mac_via_irq) and the SCC at level 2.
    /// Returns the CPU clocks used.
    @discardableResult
    public mutating func step() throws -> Int {
        var clocks: Int
        if cpu.isStopped {
            clocks = Self.stoppedStepClocks
        } else {
            clocks = try cpu.step(memory: &bus)
            executedInstructions += 1
        }
        advance(clocks)
        let interruptLevel = bus.scc.interruptRequested || bus.scsi.interruptRequested && bus.scsiInterruptEnabled
            ? 2 : (bus.via.interruptRequested ? 1 : 0)
        if interruptLevel != 0, try cpu.interrupt(level: interruptLevel, memory: &bus) {
            advance(MC68000.interruptClocks)
            clocks += MC68000.interruptClocks
        }
        return clocks
    }

    private mutating func advance(_ clocks: Int) {
        elapsedClocks += UInt64(clocks)
        bus.advanceADB(clocks)
        bus.swim.advance(clocks)
        bus.scc.advance(clocks)
        viaClockRemainder += clocks
        bus.via.tick(count: viaClockRemainder / Self.clocksPerVIATick)
        viaClockRemainder %= Self.clocksPerVIATick
        rtcClocks += clocks
        while rtcClocks >= Self.clocksPerRTCHalfSecond {
            rtcClocks -= Self.clocksPerRTCHalfSecond
            rtcClockHigh.toggle()
            if !rtcClockHigh { bus.rtc.seconds &+= 1 }
            bus.via.setLine(.ca2, high: rtcClockHigh)
        }
        var remaining = clocks
        while remaining > 0 {
            let boundary = isVerticalBlank ? Self.verticalBlankClocks : Self.clocksPerFrame
            let scanline = frameClocks / Self.clocksPerScanline
            let lineEnd = (scanline + 1) * Self.clocksPerScanline
            let span = min(remaining, lineEnd - frameClocks)
            frameClocks += span
            remaining -= span
            if frameClocks == lineEnd { sampleAudio(scanline: scanline) }
            if frameClocks == boundary {
                if frameClocks == Self.clocksPerFrame { frameClocks = 0 }
                // MAME vblank_w drives the inverse of blanking onto CA1.
                bus.via.setLine(.ca1, high: !isVerticalBlank)
            }
        }
    }
}
