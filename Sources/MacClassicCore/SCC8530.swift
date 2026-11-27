/// Idle Z8530 register model with disconnected serial ports.
/// Register selection, read aliases and reset masks follow MAME z80scc.cpp.
/// No serial clocks or incoming edges are generated; active operations fail explicitly.
public struct SCC8530: Equatable, Sendable {
    public enum Channel: Int, Sendable { case b, a }
    public enum UnsupportedOperation: Error, Equatable {
        case receive, transmit, transfer, baudGenerator, loopback, clockRecovery
        case command(UInt8)
    }

    // Unspecified power-on register bits are deterministically zero.
    private var registers = [[UInt8]](repeating: [UInt8](repeating: 0, count: 16), count: 2)
    public private(set) var selectedRegister: UInt8 = 0
    public private(set) var vector: UInt8 = 0
    public private(set) var masterControl: UInt8 = 0xC0

    public init() { reset() }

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
        case 0, 4: return 0x44 // TX buffer empty, TX underrun/EOM; CTS/DCD unasserted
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

    public func readData(channel: Channel) -> UInt8 {
        // Empty FIFO reads return zero; RR0 never advertises received data.
        0
    }

    public mutating func writeData(_ value: UInt8, channel: Channel) throws {
        throw UnsupportedOperation.transfer
    }

    public mutating func writeControl(_ value: UInt8, channel: Channel) throws {
        let register = selectedRegister
        // Validate before changing either the pointer or register state.
        switch register {
        case 0:
            if value & 0x38 == 0x18 { throw UnsupportedOperation.command(value) } // send abort
            if value & 0xC0 != 0 { throw UnsupportedOperation.command(value) } // active CRC commands
        case 3:
            if value & 1 != 0 { throw UnsupportedOperation.receive }
        case 5:
            if value & 0x18 != 0 { throw UnsupportedOperation.transmit }
        case 8: throw UnsupportedOperation.transfer
        case 14:
            if value & 1 != 0 { throw UnsupportedOperation.baudGenerator }
            if value & 0x18 != 0 { throw UnsupportedOperation.loopback }
            if value & 0xE0 != 0 && value & 0xE0 != 0x60 {
                throw UnsupportedOperation.clockRecovery
            }
        default: break
        }
        selectedRegister = 0
        switch register {
        case 0:
            registers[channel.rawValue][0] = value
            selectedRegister = value & 7
            if value & 0x38 == 8 { selectedRegister |= 8 }
            // Reset status/TX pending/error/IUS commands are idle with no events.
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
