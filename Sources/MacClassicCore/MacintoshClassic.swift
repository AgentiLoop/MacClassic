import M68K

public struct MacintoshClassic {
    /// CPU clocks per VIA E clock (MAME: VIA at C7M/10).
    public static let clocksPerVIATick = 10
    /// CPU clocks that pass per `step()` while the CPU is stopped.
    public static let stoppedStepClocks = 10

    public private(set) var cpu = MC68000()
    public var bus: MacintoshBus
    public private(set) var elapsedClocks: UInt64 = 0
    public private(set) var executedInstructions: UInt64 = 0
    private var viaClockRemainder = 0

    public init(rom: [UInt8]) throws {
        bus = try MacintoshBus(rom: rom)
        try reset()
    }

    /// Reset the machine without erasing RAM. Recreate the CPU so STOP and
    /// diagnostic state cannot leak across an external machine reset.
    public mutating func reset() throws {
        bus.resetDevices()
        cpu = MC68000()
        try cpu.reset(memory: &bus)
        elapsedClocks = 0
        executedInstructions = 0
        viaClockRemainder = 0
    }

    /// Executes one instruction (or, while stopped, lets `stoppedStepClocks` pass),
    /// advances the devices by the time taken and presents pending interrupts.
    /// The VIA interrupts at level 1 (MAME mac_via_irq). Returns the CPU clocks used.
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
        let interruptLevel = bus.scsi.interruptRequested && bus.scsiInterruptEnabled
            ? 2 : (bus.via.interruptRequested ? 1 : 0)
        if interruptLevel != 0, try cpu.interrupt(level: interruptLevel, memory: &bus) {
            advance(MC68000.interruptClocks)
            clocks += MC68000.interruptClocks
        }
        return clocks
    }

    private mutating func advance(_ clocks: Int) {
        elapsedClocks += UInt64(clocks)
        viaClockRemainder += clocks
        bus.via.tick(count: viaClockRemainder / Self.clocksPerVIATick)
        viaClockRemainder %= Self.clocksPerVIATick
    }
}
