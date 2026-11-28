/// Z8530 registers with disconnected receivers and timed BRG-clocked SDLC output.
/// Register selection, read aliases and reset masks follow MAME z80scc.cpp.
/// No incoming edges or serial interrupts are generated; unsupported transfers fail.
public struct SCC8530: Equatable, Sendable {
    public enum Channel: Int, Sendable { case b, a }
    public enum UnsupportedOperation: Error, Equatable {
        case receive, transmit, transfer, baudGenerator, loopback, clockRecovery
        case command(UInt8)
    }

    // Unspecified power-on register bits are deterministically zero.
    private var registers = [[UInt8]](repeating: [UInt8](repeating: 0, count: 16), count: 2)
    private var transmitClocks = [0, 0]
    private var transmitBuffered = [false, false]
    private var transmitUnderrun = [true, true]
    private var crcClocks = [0, 0]
    public private(set) var selectedRegister: UInt8 = 0
    public private(set) var vector: UInt8 = 0
    public private(set) var masterControl: UInt8 = 0xC0
    /// Quadra bring-up mode: operations the Classic path rejects are accepted. Transmit
    /// completes instantly; with local loopback (WR14 bit 4) the byte is received on the
    /// same channel. No line I/O, timing or serial interrupts are modelled.
    public var permissive = false
    private var received: [[UInt8]] = [[], []]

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
        case 1, 5: return 7 // all sent, reset residue code, no receive errors
        case 2, 6:
            if channel == .a { return vector }
            // Channel B inserts the no-interrupt code regardless of WR9 VIS.
            return masterControl & 0x10 != 0 ? (vector & 0x8F) | 0x60 : (vector & 0xF1) | 6
        case 3, 7, 10, 14: return 0 // no pending interrupts or sync errors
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

    /// Advances disconnected, BRG-clocked SDLC transmission in CPU clocks.
    /// The Classic's SCC clock is CPU * 15/32; counters use 1/15 CPU-clock units.
    /// Wire output, bit stuffing, external clocks and serial IRQs are not modelled.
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
                    if transmitClocks[index] == 0 && !transmitBuffered[index]
                        && !transmitUnderrun[index] && registers[index][5] & 1 != 0 {
                        transmitUnderrun[index] = true
                        crcClocks[index] = bitClocks(index) * 16
                    }
                } else if transmitBuffered[index] && registers[index][5] & 8 != 0 {
                    transmitBuffered[index] = false
                    transmitClocks[index] = bitClocks(index) * 8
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

    public mutating func writeData(_ value: UInt8, channel: Channel) throws {
        let index = channel.rawValue
        let timedSDLC = registers[index][4] == 0x20 && registers[index][5] & 0x78 == 0x68
            && registers[index][11] & 0x18 == 0x10 && registers[index][14] & 1 != 0
        if permissive && (registers[index][14] & 0x10 != 0 || !timedSDLC) {
            if registers[index][14] & 0x10 != 0 && received[index].count < 3 { received[index].append(value) }
            return
        }
        // Only the disconnected 8-bit SDLC/BRG path is implemented so far.
        guard registers[index][4] == 0x20, registers[index][5] & 0x78 == 0x68,
              registers[index][11] & 0x18 == 0x10, registers[index][14] & 1 != 0,
              !transmitBuffered[index], crcClocks[index] == 0 else {
            throw UnsupportedOperation.transfer
        }
        transmitBuffered[index] = true
    }

    public mutating func writeControl(_ value: UInt8, channel: Channel) throws {
        let register = selectedRegister
        // Validate before changing either the pointer or register state.
        switch register {
        case 0:
            if value & 0x38 == 0x18 && !permissive { throw UnsupportedOperation.command(value) } // send abort
        case 5:
            if value & 0x10 != 0 && !permissive { throw UnsupportedOperation.transmit } // send break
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
            // CRC generator resets need no wire state on disconnected ports.
            // Reset status/TX pending/error/IUS commands have no pending IRQs.
        case 2: vector = value
        case 9:
            masterControl = value
            switch value & 0xC0 {
            case 0x40: resetChannel(.b)
            case 0x80: resetChannel(.a)
            case 0xC0: reset()
            default: break
            }
        default: registers[channel.rawValue][Int(register)] = value
        }
    }
}
