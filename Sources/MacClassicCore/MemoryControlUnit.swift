/// Quadra 700/900 Memory Control Unit (MCU) at $5000E000, inferred bring-up model.
/// Quadra 900 Developer Note: banks start on 64 MB boundaries; the ROM sizes them and
/// stores the sizes in MCU registers, after which the banks decode contiguously.
/// The register layout is not documented there. Observed with ROM 420DBFF3: each
/// long register at offset 4×n latches bit 0 of the value written, so a configuration
/// word is written serially as value >> n. The ROM writes $124F0810 to registers 0–32,
/// sizes RAM in 64 MB windows, rewrites registers 0–17 unchanged, and finally writes 1
/// to register 0. As an assumption, register 0 set selects contiguous decoding.
public struct MemoryControlUnit: Equatable, Sendable {
    public private(set) var configuration: UInt64 = 0

    public init() {}

    public var contiguous: Bool { configuration & 1 != 0 }

    public mutating func reset() { configuration = 0 }

    public func read(_ offset: Int) -> UInt8 {
        offset & 3 == 3 ? UInt8(truncatingIfNeeded: (configuration >> UInt64(offset / 4)) & 1) : 0
    }

    /// Only the low byte of each long register carries the latched bit.
    public mutating func write(_ value: UInt8, to offset: Int) {
        guard offset & 3 == 3, offset / 4 < 64 else { return }
        let bit = UInt64(1) << UInt64(offset / 4)
        configuration = value & 1 != 0 ? configuration | bit : configuration & ~bit
    }
}
