import Foundation

/// The keyboard and mouse on the ADB, as the Egret sees them: whole commands in, whole
/// replies out. The same two devices as `ADBTransceiver` has, without its wire protocol.
public struct ADBDevices: Equatable, Sendable {
    public private(set) var keyboardAddress: UInt8 = 2
    public private(set) var mouseAddress: UInt8 = 3
    private var keys: [UInt8] = []
    private var pressedKeys: Set<UInt8> = []
    private var mouseDX = 0, mouseDY = 0
    private var mouseDown = false
    private var mouseChanged = false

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

    /// Relative guest pixels; positive Y moves down.
    public mutating func mouse(dx: Int, dy: Int, down: Bool) {
        guard dx != 0 || dy != 0 || down != mouseDown else { return }
        mouseDX += dx
        mouseDY += dy
        mouseDown = down
        mouseChanged = true
    }

    public mutating func releaseInput() {
        for code in pressedKeys.sorted() { key(code, down: false) }
        mouse(dx: 0, dy: 0, down: false)
    }

    /// The address of a device with something to say, the keyboard first.
    public var pendingAddress: UInt8? {
        if !keys.isEmpty { return keyboardAddress }
        if mouseChanged { return mouseAddress }
        return nil
    }

    /// Carries out one ADB command. Nil is no reply: nothing at that address, or a device
    /// with nothing to say.
    public mutating func command(_ command: UInt8, data: [UInt8]) -> [UInt8]? {
        let address = command >> 4, register = command & 3
        switch command & 0x0F {
        case 0:
            self = ADBDevices()
        case 1:
            if address == keyboardAddress { keys.removeAll() }
            if address == mouseAddress { (mouseDX, mouseDY, mouseChanged) = (0, 0, false) }
        case 8...11:
            // Listen register 3 moves a device: handler $FE always, 0 and 1 as well.
            guard register == 3, data.count >= 2, [0xFE, 0, 1].contains(data[1]) else { break }
            if address == keyboardAddress { keyboardAddress = data[0] & 15 }
            else if address == mouseAddress { mouseAddress = data[0] & 15 }
        case 12...15:
            guard address == keyboardAddress || address == mouseAddress else { return nil }
            if register == 3 { return [0x60 | address, 1] }
            guard register == 0 else { return nil }
            if address == keyboardAddress {
                guard !keys.isEmpty else { return nil }
                let first = keys.removeFirst()
                return [first, keys.isEmpty ? 0xFF : keys.removeFirst()]
            }
            guard mouseChanged else { return nil }
            let dx = max(-64, min(63, mouseDX)), dy = max(-64, min(63, mouseDY))
            mouseDX -= dx
            mouseDY -= dy
            mouseChanged = mouseDX != 0 || mouseDY != 0
            return [(mouseDown ? 0 : 0x80) | (UInt8(truncatingIfNeeded: dy) & 0x7F), 0x80 | (UInt8(truncatingIfNeeded: dx) & 0x7F)]
        default: break
        }
        return nil
    }
}

/// The Egret of the Macintosh LC family and Classic II: a 68HC05 that owns the ADB, the
/// clock, parameter RAM and the reset line, and talks to the Macintosh through the VIA's
/// shift register and three port B lines. This is the protocol, not the firmware: what
/// Apple's Egret Manager (ROM) sends and expects, with invented delays.
///
///     PB3 (to the VIA)   transceiver session, low while the Egret has a packet to send
///     PB4 (from the VIA) VIA full: a byte is in the shift register, or was taken from it
///     PB5 (from the VIA) system session: the Macintosh is sending, or is taking a packet
///
/// A packet from the Macintosh is a type (0 ADB, 1 pseudo), a command and data. The Egret
/// answers every one with an attention byte, the type, a flags byte, the command and data.
public struct Egret: Equatable, Sendable {
    /// VIA E clocks (1.28 µs) the Egret takes over each step. The ROM allows it 100 µs.
    static let byteDelay = 40
    static let replyDelay = 160
    static let ticksPerSecond = 783_360
    /// Devices with something to say are asked every 11 ms while autopoll is on.
    static let autopollTicks = 8_617

    /// MACCLASSIC_EGRET_TRACE=1 prints every packet (bring-up diagnostic).
    static let trace = ProcessInfo.processInfo.environment["MACCLASSIC_EGRET_TRACE"] != nil
    public var devices = ADBDevices()
    /// Seconds since January 1, 1904.
    public var seconds: UInt32 = 0
    public var parameterRAM = [UInt8](repeating: 0, count: 256)
    /// Low on PB3 while the Egret has a packet for the Macintosh.
    public private(set) var transceiverSession = false
    /// The Macintosh asked for a restart, or to be switched off.
    public var resetRequested = false
    public private(set) var powerOffRequested = false
    public private(set) var autopoll = false
    /// The byte last sent to the DFAC sound chip; its top three bits set the volume.
    public private(set) var soundControl: UInt8 = 0xE0
    public private(set) var oneSecondMode: UInt8 = 0

    private enum State: Equatable, Sendable {
        case idle
        /// The Macintosh holds system session and sends bytes.
        case receiving
        /// The attention byte is in the shift register; the packet follows system session.
        case attention
        /// A byte of the packet is in the shift register, to be acknowledged with VIA full.
        case sending
    }
    private enum Action: Equatable, Sendable { case none, clockIn, begin, shiftOut }
    private var state = State.idle
    private var action = Action.none
    private var delay = 0
    private var systemSession = false
    private var viaFull = false
    private var command: [UInt8] = []
    private var outbox: [[UInt8]] = []
    private var packet: [UInt8] = []
    private var index = 0
    private var acknowledged = false
    private var secondTicks = 0
    private var pollTicks = 0
    private var timeSent = false

    public init() {
        let now = Date()
        seconds = UInt32(truncatingIfNeeded: Int(now.timeIntervalSince1970) + 2_082_844_800
                         + TimeZone.current.secondsFromGMT(for: now))
    }

    /// The reset line: the conversation ends and the modes return to their defaults. The
    /// clock, parameter RAM and the devices' addresses are kept.
    public mutating func reset(via: inout VIA6522) {
        state = .idle
        action = .none
        (systemSession, viaFull, transceiverSession) = (false, false, false)
        command.removeAll()
        outbox.removeAll()
        (autopoll, oneSecondMode, timeSent) = (false, 0, false)
        (resetRequested, powerOffRequested) = (false, false)
        via.setLine(.cb1, high: true)
        via.setLine(.cb2, high: true)
        drive(&via)
    }

    private func drive(_ via: inout VIA6522) {
        via.inputB = (via.inputB & ~0x08) | (transceiverSession ? 0 : 0x08)
    }

    private mutating func schedule(_ next: Action, after ticks: Int) {
        action = next
        delay = ticks
    }

    /// Port B changed: PB4 is VIA full and PB5 system session, both high when asserted.
    public mutating func lines(portB: UInt8, via: inout VIA6522) {
        let session = portB & 0x20 != 0, full = portB & 0x10 != 0
        let sessionWas = systemSession, fullWas = viaFull
        (systemSession, viaFull) = (session, full)
        if session && !sessionWas {
            if state == .attention {
                schedule(.shiftOut, after: Self.byteDelay)
            } else if state == .idle {
                state = .receiving
                command.removeAll(keepingCapacity: true)
                action = .none
            }
        }
        if full && !fullWas && session {
            if state == .receiving { schedule(.clockIn, after: Self.byteDelay) }
            else if state == .sending { acknowledged = true }
        }
        if !full && fullWas && state == .sending && acknowledged && session && index < packet.count {
            schedule(.shiftOut, after: Self.byteDelay)
        }
        if !session && sessionWas {
            switch state {
            case .receiving:
                state = .idle
                action = .none
                if !command.isEmpty { execute() }
            case .attention, .sending where index < packet.count && !acknowledged && index <= 1:
                // The Macintosh started a packet of its own as this one began, and has
                // backed off: offer this one again from its first byte.
                index = 0
                state = .attention
                action = .none
            case .sending:
                // Done, or the Macintosh has read all it wants of an open-ended reply.
                transceiverSession = false
                state = .idle
                action = .none
            case .idle: break
            }
        }
        drive(&via)
    }

    /// One VIA E clock.
    public mutating func tick(via: inout VIA6522) {
        secondTicks += 1
        if secondTicks == Self.ticksPerSecond {
            secondTicks = 0
            seconds &+= 1
            if oneSecondMode != 0 { queueTick() }
        }
        if autopoll {
            pollTicks += 1
            if pollTicks >= Self.autopollTicks {
                pollTicks = 0
                if state == .idle, outbox.isEmpty, let address = devices.pendingAddress {
                    let talk = address << 4 | 0x0C
                    if let data = devices.command(talk, data: []) { outbox.append([0, 0x40, talk] + data) }
                }
            }
        }
        if action == .none {
            guard state == .idle, !outbox.isEmpty, !systemSession, !viaFull else { return }
            schedule(.begin, after: Self.replyDelay)
            return
        }
        delay -= 1
        guard delay <= 0 else { return }
        let due = action
        action = .none
        switch due {
        case .clockIn:
            var byte: UInt8 = 0
            for _ in 0..<8 {
                via.setLine(.cb1, high: false)
                byte = byte << 1 | (via.serialOutput ? 1 : 0)
                via.setLine(.cb1, high: true)
            }
            if state == .receiving { command.append(byte) }
        case .begin:
            // Only into a shift register that is set to shift in, with the lines at rest.
            guard state == .idle, !outbox.isEmpty, !systemSession, !viaFull, via.auxiliaryControl & 0x10 == 0 else { return }
            packet = outbox.removeFirst()
            index = 0
            transceiverSession = true
            state = .attention
            shift(0xAA, into: &via)
        case .shiftOut:
            guard state == .attention || state == .sending, index < packet.count else { return }
            if via.auxiliaryControl & 0x10 != 0 {
                // The Macintosh is shifting a byte of its own out: clock it, so that it
                // looks at transceiver session and backs off.
                for _ in 0..<8 {
                    via.setLine(.cb1, high: false)
                    via.setLine(.cb1, high: true)
                }
                return
            }
            // Transceiver session ends before the last byte, which is how the Macintosh
            // knows it is the last.
            if index == packet.count - 1 { transceiverSession = false }
            state = .sending
            acknowledged = false
            shift(packet[index], into: &via)
            index += 1
        case .none: break
        }
        drive(&via)
    }

    private func shift(_ byte: UInt8, into via: inout VIA6522) {
        for bit in 0..<8 {
            via.setLine(.cb1, high: false)
            via.setLine(.cb2, high: byte & (0x80 >> bit) != 0)
            via.setLine(.cb1, high: true)
        }
    }

    private mutating func queueTick() {
        // Mode 3 sends the time once and short ticks after it; mode 1 the time every second.
        let time = oneSecondMode == 1 || (oneSecondMode == 3 && !timeSent)
        timeSent = true
        guard outbox.count < 4 else { return }
        outbox.append(time ? [1, 0, 3] + bytes(of: seconds) : [3])
    }

    private func bytes(of value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
    }

    /// Carries out the packet in `command` and queues its reply.
    private mutating func execute() {
        defer {
            if Self.trace {
                func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02X", $0) }.joined(separator: " ") }
                print("Egret <- \(hex(command))   -> \(hex(Array((outbox.last ?? []).prefix(12))))")
            }
        }
        let type = command[0]
        guard command.count >= 2 else { return outbox.append([2, 1, type, 0]) }
        let code = command[1], data = Array(command.dropFirst(2))
        if type == 0 {
            let reply = devices.command(code, data: data)
            // A talk that nothing answers has timed out.
            let silent = reply == nil && code & 0x0C == 0x0C
            return outbox.append([0, silent ? 0x02 : 0, code] + (reply ?? []))
        }
        guard type == 1 else { return outbox.append([2, 1, type, code]) }
        var reply: [UInt8] = []
        func argument(_ at: Int) -> UInt8 { at < data.count ? data[at] : 0 }
        switch code {
        case 0x00: (autopoll, oneSecondMode) = (false, 0)
        case 0x01: autopoll = argument(0) != 0
        case 0x02:
            // The 68HC05's memory, open-ended: parameter RAM is at $0100, the rest reads 0.
            let address = Int(argument(0)) << 8 | Int(argument(1))
            reply = (address..<(address + 256)).map { (0x100..<0x200).contains($0) ? parameterRAM[$0 - 0x100] : 0 }
        case 0x03: reply = bytes(of: seconds)
        case 0x07:
            // Open-ended: the Macintosh ends system session when it has what it wants.
            reply = Array(parameterRAM[Int(argument(1))...])
        case 0x08:
            let address = Int(argument(0)) << 8 | Int(argument(1))
            for (offset, byte) in data.dropFirst(2).enumerated() where (0x100..<0x200).contains(address + offset) {
                parameterRAM[address + offset - 0x100] = byte
            }
        case 0x09:
            if data.count >= 4 { seconds = data.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }
        case 0x0A: powerOffRequested = true
        case 0x0C:
            for (offset, byte) in data.dropFirst(2).enumerated() where Int(argument(1)) + offset < 256 {
                parameterRAM[Int(argument(1)) + offset] = byte
            }
        case 0x0E: soundControl = argument(0)
        case 0x11: resetRequested = true
        case 0x15: reply = [0x01, 0x00]
        case 0x16: reply = [11]
        case 0x1A: reply = [0xFF, 0xFF]
        case 0x1B:
            oneSecondMode = argument(0)
            timeSent = false
        case 0x04, 0x05, 0x06, 0x0F: reply = [0, 0]
        case 0x10, 0x18, 0x1F: reply = [0]
        default: break
        }
        outbox.append([1, 0, code] + reply)
    }
}
