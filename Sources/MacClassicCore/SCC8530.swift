/// Z8530 registers with disconnected receivers and timed BRG-clocked output: SDLC frames,
/// as LocalTalk sends them, and asynchronous characters, as the Serial Driver does.
/// Register selection, read aliases and reset masks follow MAME z80scc.cpp.
/// Nothing is on either line: characters leave at their baud rate and are lost, a break
/// is sent to no one, and no edge ever comes in. The transmit interrupt is the only one
/// generated.
public struct SCC8530: Equatable, Sendable {
    public enum Channel: Int, Sendable { case b, a }
    public enum UnsupportedOperation: Error, Equatable {
        case receive, transfer, baudGenerator, loopback, clockRecovery
        case command(UInt8)
    }

    // Unspecified power-on register bits are deterministically zero.
    private var registers = [[UInt8]](repeating: [UInt8](repeating: 0, count: 16), count: 2)
    private var transmitClocks = [0, 0]
    private var transmitBuffered = [false, false]
    private var transmitUnderrun = [true, true]
    /// The transmit buffer emptied while WR1 enabled its interrupt, and nothing has
    /// answered yet: a write of the next character or WR0's Reset Tx Int Pending.
    private var transmitPending = [false, false]
    private var crcClocks = [0, 0]
    public private(set) var selectedRegister: UInt8 = 0
    public private(set) var vector: UInt8 = 0
    public private(set) var masterControl: UInt8 = 0xC0
    /// Quadra bring-up mode: operations the Classic path rejects are accepted. With local
    /// loopback (WR14 bit 4) a byte written is received on the same channel at once;
    /// in synchronous modes other than timed SDLC it is dropped.
    public var permissive = false
    private var received: [[UInt8]] = [[], []]
    /// The /INT output: an interrupt is pending and WR9 has the master enable set.
    public var interruptRequested: Bool { masterControl & 8 != 0 && (transmitPending[0] || transmitPending[1]) }

    public init(permissive: Bool = false) {
        self.permissive = permissive
        reset()
    }

    public func configuration(_ register: UInt8, channel: Channel) -> UInt8 {
        switch register & 15 {
        case 2: return vector
        case 9: return masterControl
        default: return registers[channel.rawValue][Int(register & 15)]
        }
    }

    public mutating func reset() {
        resetChannel(.a)
        resetChannel(.b)
        for channel in 0..<2 {
            registers[channel][10] = 0
            registers[channel][11] = 8
            registers[channel][14] = (registers[channel][14] & 0xC0) | 0x20
        }
        masterControl = (masterControl & 0x1C) | 0xC0
        selectedRegister = 0
    }

    private mutating func resetChannel(_ channel: Channel) {
        let index = channel.rawValue
        received[index] = []
        transmitClocks[index] = 0
        transmitBuffered[index] = false
        transmitUnderrun[index] = true
        transmitPending[index] = false
        crcClocks[index] = 0
        registers[index][0] = 0
        registers[index][1] &= 0x24
        registers[index][3] &= 1
        registers[index][4] = 4
        registers[index][5] = 0
        registers[index][10] &= 0x60
        registers[index][14] = (registers[index][14] & 0xC3) | 0x20
        registers[index][15] = 0xF8
        masterControl &= 0xDF
        selectedRegister = 0
    }

    public mutating func readControl(channel: Channel) -> UInt8 {
        let register = selectedRegister
        selectedRegister = 0
        switch register {
        case 0, 4:
            // A disconnected synchronous receiver cannot find a sync character/flag.
            let synchronous = registers[channel.rawValue][4] & 0x0C == 0
            let index = channel.rawValue
            let empty: UInt8 = !transmitBuffered[index] && crcClocks[index] == 0 ? 4 : 0
            // Permissive mode only fakes an idle transmitter for local loopback self-tests;
            // otherwise the Classic's timed SDLC model answers, as LocalTalk expects.
            if permissive && registers[index][14] & 0x10 != 0 { return 4 | 0x40 | (received[index].isEmpty ? 0 : 1) }
            return empty | (transmitUnderrun[index] ? 0x40 : 0) | (synchronous ? 0x10 : 0)
        case 1, 5:
            // Reset residue code, no receive errors. All Sent is low while an
            // asynchronous character is on its way out; it is always high in SDLC.
            let index = channel.rawValue
            let sending = registers[index][4] & 0x0C != 0 && (transmitBuffered[index] || transmitClocks[index] > 0)
            return sending ? 6 : 7
        case 2, 6:
            if channel == .a { return vector }
            // Channel B inserts the status regardless of WR9 VIS: transmit buffer empty
            // on A (100) before B (000), or 011 when nothing is pending. Status High
            // puts it in bits 6-4, in reverse order.
            let status: UInt8 = transmitPending[Channel.a.rawValue] ? 4 : transmitPending[Channel.b.rawValue] ? 0 : 3
            let reversed = (status & 1) << 2 | status & 2 | status >> 2
            return masterControl & 0x10 != 0 ? (vector & 0x8F) | reversed << 4 : (vector & 0xF1) | status << 1
        case 3, 7:
            // Interrupts pending, in channel A only: bit 4 is A's transmitter, bit 1 B's.
            guard channel == .a else { return 0 }
            return (transmitPending[Channel.a.rawValue] ? 0x10 : 0) | (transmitPending[Channel.b.rawValue] ? 2 : 0)
        case 10, 14: return 0 // no sync errors
        case 8: return readData(channel: channel)
        case 9, 13: return registers[channel.rawValue][13]
        case 11, 15: return registers[channel.rawValue][15] & 0xFA
        case 12: return registers[channel.rawValue][12]
        default: return 0
        }
    }

    public mutating func readData(channel: Channel) -> UInt8 {
        // Empty FIFO reads return zero; outside loopback RR0 never advertises received data.
        received[channel.rawValue].isEmpty ? 0 : received[channel.rawValue].removeFirst()
    }

    /// Advances disconnected, BRG-clocked transmission in CPU clocks.
    /// The Classic's SCC clock is CPU * 15/32; counters use 1/15 CPU-clock units.
    /// Wire output, bit stuffing and external clocks are not modelled.
    public mutating func advance(_ clocks: Int) {
        for index in 0..<2 {
            guard registers[index][14] & 1 != 0,
                  registers[index][11] & 0x18 == 0x10 else { continue }
            var remaining = clocks * 15
            while remaining > 0 {
                if crcClocks[index] > 0 {
                    let span = min(remaining, crcClocks[index])
                    crcClocks[index] -= span
                    remaining -= span
                } else if transmitClocks[index] > 0 {
                    let span = min(remaining, transmitClocks[index])
                    transmitClocks[index] -= span
                    remaining -= span
                    if transmitClocks[index] == 0 && !transmitBuffered[index] && registers[index][4] & 0x0C == 0
                        && !transmitUnderrun[index] && registers[index][5] & 1 != 0 {
                        transmitUnderrun[index] = true
                        crcClocks[index] = bitClocks(index) * 16
                    }
                } else if transmitBuffered[index] && registers[index][5] & 8 != 0 {
                    transmitBuffered[index] = false
                    transmitClocks[index] = characterClocks(index)
                    if registers[index][1] & 2 != 0 { transmitPending[index] = true }
                } else {
                    break
                }
            }
        }
    }

    private func bitClocks(_ index: Int) -> Int {
        let constant = Int(registers[index][12]) | Int(registers[index][13]) << 8
        return 64 * (constant + 2)
    }

    /// Counter units for one character in the shifter: eight bits of an SDLC frame, or
    /// an asynchronous character with its start, parity and stop bits at WR4's clock rate.
    private func characterClocks(_ index: Int) -> Int {
        let mode = registers[index][4]
        guard mode & 0x0C != 0 else { return bitClocks(index) * 8 }
        let data = [5, 7, 6, 8][Int(registers[index][5] >> 5 & 3)]
        let halfBits = 2 * (1 + data + Int(mode & 1)) + [0, 2, 3, 4][Int(mode >> 2 & 3)]
        return bitClocks(index) * [1, 16, 32, 64][Int(mode >> 6)] * halfBits / 2
    }

    public mutating func writeData(_ value: UInt8, channel: Channel) throws {
        let index = channel.rawValue
        if permissive && registers[index][14] & 0x10 != 0 {
            if received[index].count < 3 { received[index].append(value) }
            return
        }
        if registers[index][4] & 0x0C != 0 {
            // Asynchronous: the character waits for the shifter, replacing one that
            // was still waiting, and then goes out to a line with nothing on it.
            transmitPending[index] = false
            transmitBuffered[index] = true
            return
        }
        let timedSDLC = registers[index][4] == 0x20 && registers[index][5] & 0x78 == 0x68
            && registers[index][11] & 0x18 == 0x10 && registers[index][14] & 1 != 0
        if permissive && !timedSDLC { return }
        // Of the synchronous modes only the disconnected 8-bit SDLC/BRG path is implemented.
        guard registers[index][4] == 0x20, registers[index][5] & 0x78 == 0x68,
              registers[index][11] & 0x18 == 0x10, registers[index][14] & 1 != 0,
              !transmitBuffered[index], crcClocks[index] == 0 else {
            throw UnsupportedOperation.transfer
        }
        transmitPending[index] = false
        transmitBuffered[index] = true
    }

    public mutating func writeControl(_ value: UInt8, channel: Channel) throws {
        let register = selectedRegister
        // Validate before changing either the pointer or register state.
        switch register {
        case 0:
            if value & 0x38 == 0x18 && !permissive { throw UnsupportedOperation.command(value) } // send abort
        case 8:
            try writeData(value, channel: channel)
            selectedRegister = 0
            return
        case 14:
            if value & 0x18 != 0 && !permissive { throw UnsupportedOperation.loopback }
            // DPLL search receives no edges on disconnected lines.
            // BRG zero-count interrupts are not modelled.
        default: break
        }
        selectedRegister = 0
        switch register {
        case 0:
            registers[channel.rawValue][0] = value
            selectedRegister = value & 7
            if value & 0x38 == 8 { selectedRegister |= 8 }
            if value & 0xC0 == 0xC0 {
                transmitUnderrun[channel.rawValue] = false
            }
            if value & 0x38 == 0x28 { transmitPending[channel.rawValue] = false } // Reset Tx Int Pending
            // CRC generator resets need no wire state on disconnected ports.
            // Reset status/error commands have nothing to reset, and with INTACK tied
            // high, as in a Macintosh, no interrupt is ever under service.
        case 2: vector = value
        case 9:
            masterControl = value
            switch value & 0xC0 {
            case 0x40: resetChannel(.b)
            case 0x80: resetChannel(.a)
            case 0xC0: reset()
            default: break
            }
        case 1:
            registers[channel.rawValue][1] = value
            if value & 2 == 0 { transmitPending[channel.rawValue] = false }
        default: registers[channel.rawValue][Int(register)] = value
        }
    }
}
