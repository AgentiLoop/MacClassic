/// High-level SE/Classic ADB transceiver with no attached devices.
/// State/empty-response semantics follow mini vMac ADBEMDEV.c (ADB_DoNewState).
/// This is not PIC firmware emulation or a model of the single-wire ADB waveform.
public struct ADBTransceiver: Equatable, Sendable {
    /// Assumed CPU-clock delays, not measured hardware timings. Each bit's falling
    /// and rising CB1 edges are delivered together at an instruction boundary.
    public static let turnaroundClocks = 4096
    public static let clocksPerBit = 128
    public static let byteClocks = turnaroundClocks + 8 * clocksPerBit

    public private(set) var state: UInt8 = 3
    public private(set) var lastCommand: UInt8 = 0
    public private(set) var lastHostByte: UInt8 = 0
    public private(set) var statusHigh = true
    public var isTransferring: Bool { bitsRemaining != 0 }
    private var listening = false
    private var bitsRemaining = 0
    private var clocksUntilBit = 0
    private var received: UInt8 = 0

    public init() {}

    /// PB5:PB4 = command (0), even/odd data (1/2), idle (3).
    /// Rewriting the same state does not request another byte. A changed state
    /// replaces any unfinished transfer; idle cancels it and releases status.
    public mutating func select(_ newState: UInt8) {
        let newState = newState & 3
        guard newState != state else { return }
        state = newState
        statusHigh = true
        received = 0
        bitsRemaining = state == 3 ? 0 : 8
        clocksUntilBit = Self.turnaroundClocks + Self.clocksPerBit
        if state == 0 { listening = false }
    }

    public mutating func advance(_ clocks: Int, via: inout VIA6522) {
        var remaining = clocks
        while bitsRemaining > 0 && remaining >= clocksUntilBit {
            remaining -= clocksUntilBit
            clocksUntilBit = Self.clocksPerBit
            // Capture the host's output after its falling-edge shift. Empty-bus
            // replies release CB2 high, so the VIA samples eight ones on rising edges.
            via.setLine(.cb1, high: false)
            received = (received << 1) | (via.serialOutput ? 1 : 0)
            via.setLine(.cb2, high: true)
            via.setLine(.cb1, high: true)
            bitsRemaining -= 1
            if bitsRemaining == 0 {
                if state == 0 {
                    lastCommand = received
                    listening = received & 0x0C == 0x08
                } else if listening {
                    lastHostByte = received // No device consumes listen data.
                } else {
                    statusHigh = false // $FF plus active-low PB3 means no response.
                }
            }
        }
        if bitsRemaining > 0 { clocksUntilBit -= remaining }
        driveStatus(via: &via)
    }

    public func driveStatus(via: inout VIA6522) {
        via.inputB = (via.inputB & ~0x08) | (statusHigh ? 0x08 : 0)
    }

    /// Establish the idle line levels before the caller resets the VIA's flags.
    public mutating func reset(via: inout VIA6522) {
        self = Self()
        via.setLine(.cb1, high: true)
        via.setLine(.cb2, high: true)
        driveStatus(via: &via)
    }
}
