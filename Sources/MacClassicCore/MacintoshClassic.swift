import M68K

public struct MacintoshClassic {
    public private(set) var cpu = MC68000()
    public var bus: MacintoshBus
    public private(set) var elapsedClocks: UInt64 = 0
    public private(set) var executedInstructions: UInt64 = 0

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
    }

    @discardableResult
    public mutating func step() throws -> Int {
        let clocks = try cpu.step(memory: &bus)
        if clocks > 0 {
            elapsedClocks += UInt64(clocks)
            executedInstructions += 1
        }
        return clocks
    }
}
