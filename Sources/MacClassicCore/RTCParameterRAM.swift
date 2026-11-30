/// Serial parameter RAM in the Classic's 343-0042 RTC. Session-local storage;
/// resetting the serial interface does not erase the battery-backed bytes.
/// Protocol reference: MAME src/mame/apple/macrtc.cpp (MSB first, falling clock).
struct RTCParameterRAM {
    private var ram = [UInt8](repeating: 0, count: 256)
    /// Seconds since 1904 (local time). The owning machine seeds and advances it.
    var seconds: UInt32 = 0
    private var protected = false
    private var pins: UInt8 = 7
    private var shift: UInt8 = 0
    private var bits = 0
    private var command: UInt8 = 0
    private var address = 0
    private enum Phase { case command, extendedAddress, write, extendedWrite, read, complete }
    private var phase = Phase.command
    private(set) var data: UInt8 = 0

    /// Direct access to a battery-backed byte by extended address, bypassing write protection.
    subscript(pram address: Int) -> UInt8 {
        get { ram[address] }
        set { ram[address] = newValue }
    }

    mutating func resetSerial() {
        pins = 7
        shift = 0
        bits = 0
        phase = .command
        data = 0
    }

    mutating func drive(_ value: UInt8) {
        let previous = pins
        pins = value & 7
        if (previous ^ pins) & 4 != 0 {
            phase = .command
            shift = 0
            bits = 0
            data = 0
        }
        guard pins & 4 == 0, previous & 2 != 0, pins & 2 == 0 else { return }
        if phase == .read {
            data = (shift >> 7) & 1
            shift <<= 1
            bits -= 1
            if bits == 0 { phase = .complete }
            return
        }
        guard phase != .complete else { return }
        shift = (shift << 1) | (pins & 1)
        bits += 1
        guard bits == 8 else { return }
        let byte = shift
        shift = 0
        bits = 0
        switch phase {
        case .command:
            command = byte
            if byte & 0x78 == 0x38 {
                phase = .extendedAddress
            } else if byte & 0x80 != 0 {
                let register = Int((byte >> 2) & 31)
                if register < 8 {
                    beginRead(UInt8(truncatingIfNeeded: seconds >> ((register & 3) * 8)))
                } else if let index = legacyAddress(register) {
                    beginRead(ram[index])
                } else {
                    beginRead(0)
                }
            } else {
                phase = .write
            }
        case .extendedAddress:
            address = Int(command & 7) * 32 + Int((byte & 0x7C) >> 2)
            if command & 0x80 != 0 { beginRead(ram[address]) }
            else { phase = .extendedWrite }
        case .extendedWrite:
            if !protected { ram[address] = byte }
            phase = .complete
        case .write:
            let register = Int((command >> 2) & 31)
            if register == 13 {
                protected = byte & 0x80 != 0
            } else if !protected {
                if register < 8 {
                    let shift = (register & 3) * 8
                    seconds = (seconds & ~(UInt32(0xFF) << shift)) | UInt32(byte) << shift
                } else if let index = legacyAddress(register) {
                    ram[index] = byte
                }
            }
            phase = .complete
        case .read, .complete: break
        }
    }

    private mutating func beginRead(_ value: UInt8) {
        shift = value
        bits = 8
        phase = .read
    }

    /// The 20 original PRAM bytes are the same cells as extended addresses $08–$0B and
    /// $10–$1F (MAME macrtc.cpp indexes m_pram by the register number). The ROM keeps its
    /// 'NuMc' validity signature at extended $0C–$0F, between the two groups.
    private func legacyAddress(_ register: Int) -> Int? {
        (8...11).contains(register) || (16...31).contains(register) ? register : nil
    }
}
