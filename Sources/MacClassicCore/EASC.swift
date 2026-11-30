/// Quadra 700 EASC (343S1036), offsets relative to $50014000.
/// FIFO/status/SRC behavior follows MAME src/devices/sound/asc.cpp (BSD-3-Clause,
/// R. Belmont and Tim Douglas). Recording and analog channel gain are not modelled.
public struct EASC: Equatable, Sendable {
    public static let version: UInt8 = 0xB0
    public static let sampleRate = 44_100
    public private(set) var registers = [UInt8](repeating: 0, count: 0x800)
    public private(set) var interruptRequested = false
    private struct Channel: Equatable, Sendable {
        var bytes = [UInt8](repeating: 0, count: 1024)
        var read = 0, write = 0, count = 0
        var irqDisabled: UInt8 = 1
        var phase = 0, sample = 0
        var position = 0, subposition = 0, packed: UInt8 = 0, parameter: UInt8 = 0
        var previous = 0, older = 0
    }
    private var channels = [Channel(), Channel()]
    private var clock = 0
    private var samples: [Float] = []
    private var speakerInput = [Float](repeating: 0, count: 2)
    private var speakerOutput = [Float](repeating: 0, count: 2)

    public init() {}
    public mutating func reset() { self = EASC() }

    /// AC-coupled host output. The digital DAC can hold a nonzero value indefinitely
    /// (including while disabled); sending that DC through host underruns makes clicks.
    /// Keep the digital samples and guest-visible FIFO/IRQ behavior unchanged.
    public mutating func drainSpeakerAudio() -> [Float] {
        var audio = drainAudio()
        for index in audio.indices {
            let ch = index & 1
            let input = audio[index]
            // One-pole DC blocker, approximately 35 Hz at 44.1 kHz.
            let output = input - speakerInput[ch] + 0.995 * speakerOutput[ch]
            speakerInput[ch] = input
            speakerOutput[ch] = abs(output) < 1e-8 ? 0 : output
            audio[index] = speakerOutput[ch]
        }
        return audio
    }

    /// Interleaved stereo, bounded to avoid unbounded growth in headless runs.
    public mutating func drainAudio() -> [Float] {
        let result = samples
        samples.removeAll(keepingCapacity: true)
        return result
    }

    public mutating func read(_ offset: Int) -> UInt8 {
        guard offset >= 0, offset < 0x1000 else { return 0xFF }
        if offset < 0x800 { return channels[offset >> 10].bytes[offset & 1023] }
        switch offset {
        case 0x800: return Self.version
        case 0x804:
            if registers[4] & 4 == 0 { interruptRequested = false }
            return registers[4]
        case 0x807: return 3
        case 0xF09, 0xF29: return channels[(offset >> 5) & 1].irqDisabled
        default: return registers[offset - 0x800]
        }
    }

    public mutating func write(_ value: UInt8, to offset: Int) {
        guard offset >= 0, offset < 0x1000 else { return }
        if offset < 0x800 {
            let ch = offset >> 10, shift = ch * 2
            channels[ch].bytes[channels[ch].write] = value
            channels[ch].write = (channels[ch].write + 1) & 1023
            channels[ch].count = min(1024, channels[ch].count + 1)
            if channels[ch].count >= 512 {
                registers[4] &= ~(1 << shift)
                if channels[ch].count >= 1023 { registers[4] |= 2 << shift }
            } else { registers[4] &= ~(2 << shift) }
            return
        }
        switch offset {
        case 0x801:
            if registers[1] != value & 1 { clearFIFOs() }
            registers[1] = value & 1
            registers[4] |= 8
            return
        case 0x802, 0x807: return
        case 0x803:
            if value & 0x80 != 0 { clearFIFOs(); registers[4] |= 0xA }
        case 0xE00:
            registers[4] |= 15
            interruptRequested = true
        case 0xF09, 0xF29:
            let ch = (offset >> 5) & 1
            if value & 1 != 0 { interruptRequested = false }
            else if channels[ch].irqDisabled != 0, registers[4] & (1 << (ch * 2)) != 0 {
                interruptRequested = true
            }
            channels[ch].irqDisabled = value & 1
        default: break
        }
        registers[offset - 0x800] = value
    }

    private mutating func clearFIFOs() {
        for ch in 0..<2 {
            channels[ch].read = 0
            channels[ch].write = 0
            channels[ch].count = 0
        }
    }

    private mutating func pop(_ ch: Int) -> UInt8 {
        let count = channels[ch].count
        let value = channels[ch].bytes[channels[ch].read]
        if count > 0 {
            channels[ch].read = (channels[ch].read + 1) & 1023
            channels[ch].count -= 1
        }
        let half: UInt8 = 1 << (ch * 2), empty = half << 1
        if count < 512 {
            registers[4] |= half
            if channels[ch].irqDisabled == 0 { interruptRequested = true }
        } else { registers[4] &= ~half }
        if count == 0 { registers[4] |= empty } else { registers[4] &= ~empty }
        return value
    }

    private mutating func decode(_ ch: Int, mode: Int) -> Int {
        if mode == 0 { return (Int(pop(ch)) - 128) * 256 }
        if channels[ch].position == 0 {
            channels[ch].parameter = pop(ch)
            channels[ch].subposition = 0
        }
        let bits = mode == 1 ? 8 : mode == 2 ? 4 : 2
        if channels[ch].subposition == 0 { channels[ch].packed = pop(ch) }
        let field = (Int(channels[ch].packed) >> (channels[ch].subposition * bits)) & ((1 << bits) - 1)
        channels[ch].subposition = (channels[ch].subposition + 1) % (8 / bits)
        let raw = Int(Int16(bitPattern: UInt16(field << (16 - bits))))
        let filter = Int(channels[ch].parameter >> 4 & 3)
        let base = 0x710 + ch * 0x20 + filter * 2
        let prediction = (Int(Int8(bitPattern: registers[base + 1])) * channels[ch].previous
            + Int(Int8(bitPattern: registers[base])) * channels[ch].older + 32) >> 6
        let sample = min(32767, max(-32768, (raw >> min(12, Int(channels[ch].parameter & 15))) + prediction))
        channels[ch].older = channels[ch].previous
        channels[ch].previous = sample
        channels[ch].position = (channels[ch].position + 1) % 28
        return sample
    }

    /// Same instruction clock as the Quadra raster and VIAs (`Quadra700.instructionsPerSecond`).
    /// Device progress is independent of host audio availability and buffer draining.
    public mutating func advance(instructions: Int) {
        clock += instructions * Self.sampleRate
        while clock >= Quadra700.instructionsPerSecond {
            clock -= Quadra700.instructionsPerSecond
            if registers[1] == 1 {
                for ch in 0..<2 {
                    let base = 0x700 + ch * 0x20
                    var consume = true
                    if registers[base + 8] & 0x80 != 0 {
                        channels[ch].phase += (Int(registers[base + 4]) << 8 | Int(registers[base + 5])) + 1
                        consume = channels[ch].phase >= 65536
                        channels[ch].phase &= 65535
                    }
                    if consume { channels[ch].sample = decode(ch, mode: Int(registers[base + 8] & 3)) }
                }
            } else { registers[4] |= 4 }
            if samples.count < 16_384 {
                samples.append(Float(channels[0].sample) / 32768)
                samples.append(Float(channels[1].sample) / 32768)
            }
        }
    }
}
