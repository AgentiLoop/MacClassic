/// High-level SE/Classic ADB transceiver with a standard keyboard and one-button mouse.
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
    public private(set) var keyboardAddress: UInt8 = 2
    public private(set) var mouseAddress: UInt8 = 3
    public var isTransferring: Bool { bitsRemaining != 0 }
    private var listening = false
    private var bitsRemaining = 0
    private var clocksUntilBit = 0
    private var received: UInt8 = 0
    private var outgoing: UInt8 = 0xFF
    private var reply: [UInt8] = []
    private var listenBytes: [UInt8] = []
    private var emptyReply = false
    private var idleClocks = 0
    private var keys: [UInt8] = []
    private var pressedKeys: Set<UInt8> = []
    private struct MouseEvent: Equatable, Sendable {
        var dx: Int
        var dy: Int
        var down: Bool
    }
    private var mouseEvents: [MouseEvent] = []
    private var mouseDown = false
    private var keyboardServiceEnabled = true
    private var mouseServiceEnabled = true

    public init() {}

    /// Standard ADB key transition codes, not characters. The guest handles repeat.
    public mutating func key(_ code: UInt8, down: Bool) {
        guard code < 0x7F else { return }
        if down {
            guard pressedKeys.insert(code).inserted else { return }
        } else {
            guard pressedKeys.remove(code) != nil else { return }
        }
        keys.append(code | (down ? 0 : 0x80))
    }

    /// Relative guest pixels; positive Y moves down. Button transitions stay ordered.
    public mutating func mouse(dx: Int, dy: Int, down: Bool) {
        guard dx != 0 || dy != 0 || down != mouseDown else { return }
        mouseDown = down
        if let last = mouseEvents.last, last.down == down {
            mouseEvents[mouseEvents.count - 1].dx += dx
            mouseEvents[mouseEvents.count - 1].dy += dy
        } else {
            mouseEvents.append(MouseEvent(dx: dx, dy: dy, down: down))
        }
    }

    public mutating func releaseInput() {
        for code in pressedKeys.sorted() { key(code, down: false) }
        mouse(dx: 0, dy: 0, down: false)
    }

    /// PB5:PB4 = command (0), even/odd data (1/2), idle (3).
    public mutating func select(_ newState: UInt8) {
        let newState = newState & 3
        guard newState != state else { return }
        if listening && (newState == 0 || newState == 3) { finishListen() }
        state = newState
        statusHigh = true
        received = 0
        outgoing = 0xFF
        emptyReply = false
        bitsRemaining = state == 3 ? 0 : 8
        clocksUntilBit = Self.turnaroundClocks + Self.clocksPerBit
        idleClocks = 0
        if state == 0 {
            listening = false
            reply.removeAll(keepingCapacity: true)
        } else if state != 3 && !listening {
            emptyReply = reply.isEmpty
            if !reply.isEmpty { outgoing = reply.removeFirst() }
        }
    }

    private mutating func finishListen() {
        defer { listening = false; listenBytes.removeAll(keepingCapacity: true) }
        guard lastCommand & 3 == 3, listenBytes.count == 2 else { return }
        let address = lastCommand >> 4
        let newAddress = listenBytes[0] & 15
        let handler = listenBytes[1]
        // Only handler 1 is supported. FE moves a non-colliding device; 00 also
        // updates service-request enable. Unsupported handlers leave it unchanged.
        guard handler == 0xFE || handler == 0 || handler == 1 else { return }
        if address == keyboardAddress {
            keyboardAddress = newAddress
            if handler == 0 { keyboardServiceEnabled = listenBytes[0] & 0x20 != 0 }
        } else if address == mouseAddress {
            mouseAddress = newAddress
            if handler == 0 { mouseServiceEnabled = listenBytes[0] & 0x20 != 0 }
        }
    }

    private mutating func prepareReply() {
        let address = lastCommand >> 4
        let register = lastCommand & 3
        if address == keyboardAddress {
            if register == 3 {
                reply = [(keyboardServiceEnabled ? 0x60 : 0x40) | keyboardAddress, 1]
            } else if register == 0 && !keys.isEmpty {
                let first = keys.removeFirst()
                reply = [first, keys.isEmpty ? 0xFF : keys.removeFirst()]
            }
        } else if address == mouseAddress {
            if register == 3 {
                reply = [(mouseServiceEnabled ? 0x60 : 0x40) | mouseAddress, 1]
            } else if register == 0 && !mouseEvents.isEmpty {
                let event = mouseEvents[0]
                let dx = max(-64, min(63, event.dx))
                let dy = max(-64, min(63, event.dy))
                reply = [(event.down ? 0 : 0x80) | (UInt8(truncatingIfNeeded: dy) & 0x7F),
                         0x80 | (UInt8(truncatingIfNeeded: dx) & 0x7F)]
                mouseEvents[0].dx -= dx
                mouseEvents[0].dy -= dy
                if mouseEvents[0].dx == 0 && mouseEvents[0].dy == 0 { mouseEvents.removeFirst() }
            }
        }
    }

    private mutating func completeCommand() {
        lastCommand = received
        switch received & 15 {
        case 0:
            keyboardAddress = 2
            mouseAddress = 3
            keyboardServiceEnabled = true
            mouseServiceEnabled = true
            keys.removeAll()
            pressedKeys.removeAll()
            mouseEvents.removeAll()
            mouseDown = false
        case 1:
            if received >> 4 == keyboardAddress { keys.removeAll() }
            if received >> 4 == mouseAddress { mouseEvents.removeAll() }
        case 8...11:
            listening = true
            listenBytes.removeAll(keepingCapacity: true)
        case 12...15:
            prepareReply()
        default: break
        }
    }

    public mutating func advance(_ clocks: Int, via: inout VIA6522) {
        if state == 3 && bitsRemaining == 0 && lastCommand & 0x0C == 0x0C {
            idleClocks += clocks
            let pending = (keyboardServiceEnabled && !keys.isEmpty)
                || (mouseServiceEnabled && !mouseEvents.isEmpty)
            // Idle autopoll wakes the VIA through an FF shift, not PB3 alone.
            if idleClocks >= 130240 && lastCommand & 0x0C == 0x0C
                && (!reply.isEmpty || pending) {
                idleClocks = 0
                if reply.isEmpty { prepareReply() }
                outgoing = 0xFF
                bitsRemaining = 8
                clocksUntilBit = Self.turnaroundClocks + Self.clocksPerBit
            }
        }
        var remaining = clocks
        while bitsRemaining > 0 && remaining >= clocksUntilBit {
            remaining -= clocksUntilBit
            clocksUntilBit = Self.clocksPerBit
            via.setLine(.cb1, high: false)
            received = (received << 1) | (via.serialOutput ? 1 : 0)
            via.setLine(.cb2, high: outgoing & 0x80 != 0)
            outgoing <<= 1
            via.setLine(.cb1, high: true)
            bitsRemaining -= 1
            if bitsRemaining == 0 {
                via.setLine(.cb2, high: true)
                if state == 0 {
                    completeCommand()
                } else if listening {
                    lastHostByte = received
                    if listenBytes.count < 8 { listenBytes.append(received) }
                } else if state != 3 {
                    statusHigh = !emptyReply
                }
            }
        }
        if bitsRemaining > 0 { clocksUntilBit -= remaining }
        driveStatus(via: &via)
    }

    public func driveStatus(via: inout VIA6522) {
        via.inputB = (via.inputB & ~0x08) | (statusHigh ? 0x08 : 0)
    }

    /// Establish idle line levels before the caller resets the VIA's flags.
    public mutating func reset(via: inout VIA6522) {
        self = Self()
        via.setLine(.cb1, high: true)
        via.setLine(.cb2, high: true)
        driveStatus(via: &via)
    }
}
