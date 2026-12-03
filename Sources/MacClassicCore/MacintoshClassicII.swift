import Foundation
import M68K

/// Macintosh Classic II: an MC68030 at 16 MHz on the Macintosh LC's architecture, with
/// the Eagle gate array (memory controller, VIA1, a pseudo-VIA and sound), an Egret for
/// ADB, clock and parameter RAM, an NCR 5380, an SCC and the 512×342 screen in main RAM.
/// Reference: MAME src/mame/apple/maclc.cpp (macclas2) and v8.cpp (eagle_device),
/// src/devices/machine/pseudovia.cpp and sound/asc.cpp (asc_v8_device), retrieved from
/// mamedev/mame master on December 2, 2026; not hardware-verified.
public struct MacintoshClassicII {
    /// The MC68030 core supplies no cycle counts, so guest time is counted in instructions:
    /// three to each VIA E clock (783.36 kHz), 2.35 million a second. An assumption: the
    /// Classic II was measured at about 60% of a Macintosh SE/30, whose 16 MHz MC68030 is
    /// rated near 3.9 million instructions a second.
    public static let instructionsPerVIATick = 3
    public static let instructionsPerSecond = instructionsPerVIATick * 783_360
    /// 704 pixel clocks by 370 lines at 15.6672 MHz: 13,024 VIA E clocks, 60.15 Hz.
    public static let viaTicksPerFrame = 13_024
    public static let instructionsPerFrame = UInt64(instructionsPerVIATick * viaTicksPerFrame)
    /// One sample a scanline.
    public static let audioSampleRate = 15_667_200.0 / 704

    /// With the MC68882 that Apple sold for the Classic II's expansion connector. The ROM
    /// looks for it with a MOVES from CPU space ($00022000 with SFC 7), which this bus
    /// cannot tell from a read of RAM, so the ROM finds one whether it is fitted or not;
    /// with none fitted the System then stops at its first floating-point instruction.
    public static let coprocessor = M68KFloatingPointCoprocessor.mc68882
    public var cpu = MC68030(coprocessor: coprocessor)
    public var bus: ClassicIIBus
    public private(set) var executedInstructions: UInt64 = 0
    private var pendingRoot: UInt64?
    private var pendingRootDelay = 0

    public init(rom: [UInt8]) throws {
        bus = try ClassicIIBus(rom: rom)
        try reset()
    }

    public mutating func reset() throws {
        bus.overlayEnabled = true
        bus.resetDevices()
        cpu = MC68030(coprocessor: Self.coprocessor)
        pendingRoot = nil
        try cpu.reset(memory: &bus)
        executedInstructions = 0
    }

    /// Executes one instruction (or idles while stopped), advances the devices and presents
    /// the highest pending autovector level: pseudo-VIA 2, VIA1 1 (MAME field_interrupts;
    /// the SCC's level 4 is not connected here).
    public mutating func step() throws {
        let control = cpu.translationControlRegister, root = cpu.cpuRootPointer
        try cpu.step(memory: &bus)
        if control & 0x8000_0000 != 0, cpu.translationControlRegister == control, cpu.cpuRootPointer != root {
            // _SwapMMUMode loads CRP with the flush-disable bit and TC only in the next
            // instruction: until then an MC68030 goes on translating through the entries
            // in its translation cache, which belong to the old tables. The core has no
            // such cache, so the new root waits here for TC (or for eight instructions).
            pendingRoot = cpu.cpuRootPointer
            pendingRootDelay = 8
            cpu.cpuRootPointer = root
        } else if let pending = pendingRoot {
            pendingRootDelay -= 1
            if cpu.translationControlRegister != control || pendingRootDelay == 0 {
                cpu.cpuRootPointer = pending
                pendingRoot = nil
            }
        }
        if cpu.translationControlRegister != control {
            // The ROM turns translation on with PMOVE to TC followed by JMP (An), at an
            // address the new tables do not map. An MC68030 has fetched the JMP before the
            // PMOVE takes effect; the core has no such pipeline, so the jump is made here.
            // The ROM answers at this address whatever the translation is.
            let next = try bus.readWord(at: cpu.programCounter)
            if next & 0xFFF8 == 0x4ED0 { cpu.programCounter = cpu[address: Int(next & 7)] }
        }
        executedInstructions &+= 1
        if executedInstructions % UInt64(Self.instructionsPerVIATick) == 0 { bus.tick() }
        if executedInstructions % Self.instructionsPerFrame == 0 { bus.frameTick() }
        if bus.egret.resetRequested { return try reset() }
        let level = bus.interruptLevel
        if level != 0 { try cpu.interrupt(level: level, memory: &bus) }
    }

    public mutating func run(instructions: Int) throws {
        for _ in 0..<instructions { try step() }
    }

    public var parameterRAM: [UInt8] {
        get { bus.egret.parameterRAM }
        set { if newValue.count == 256 { bus.egret.parameterRAM = newValue } }
    }
}

extension MacintoshClassicII: MediaMachine {
    public var floppyDrives: [FloppyPort] {
        get { bus.floppies }
        set { bus.floppies = newValue }
    }
    public var hasFloppyDrive: Bool { bus.hasFloppyDrive }
    public var cdromDrive: SCSICDROM? {
        get { bus.scsi.cdrom }
        set { bus.scsi.cdrom = newValue }
    }
    public func hardDisk(id: Int) -> SCSIDisk? { bus.scsi.targets[id] }
    public mutating func attachHardDisk(_ disk: SCSIDisk, id: Int) {
        var disk = disk
        disk.configuredCPUClockHz = 16_000_000
        bus.scsi.attach(disk, id: id)
    }
    public mutating func detachHardDisk(id: Int) -> SCSIDisk? { bus.scsi.detach(id: id) }
}

public enum ClassicIIBusError: Error, Equatable {
    case invalidROMSize(Int)
}

/// The sound part of the Eagle: an Apple Sound Chip cut down to one 1,024-byte FIFO, played
/// at one sample a scanline. Registers as MAME's asc_v8_device answers them.
public struct EagleSound: Equatable, Sendable {
    private var fifo = [UInt8](repeating: 0x80, count: 1024)
    private var readIndex = 0, writeIndex = 0
    public private(set) var count = 0
    private var registers = [UInt8](repeating: 0, count: 0x800)
    /// Bit 0: the FIFO is less than half full. Bit 1: it is empty.
    public private(set) var status: UInt8 = 2
    /// Level-triggered, to the pseudo-VIA.
    public private(set) var interruptRequested = false
    private var samples: [Float] = []

    public init() {}

    public mutating func reset() { self = EagleSound() }

    public mutating func read(_ offset: Int) -> UInt8 {
        guard offset >= 0x800 else { return 0 }
        switch offset - 0x800 {
        case 0: return 0xE8
        case 1, 2, 3, 0x709, 0x729: return 1
        case 5, 7, 0x0A: return 0
        case 4:
            if status & 1 == 0 { interruptRequested = false }
            return status
        default: return registers[(offset - 0x800) & 0x7FF]
        }
    }

    public mutating func write(_ value: UInt8, to offset: Int) {
        if offset < 0x400 {
            guard count < fifo.count else { return }
            fifo[writeIndex] = value
            writeIndex = (writeIndex + 1) & 0x3FF
            count += 1
            if count >= 0x200 {
                status &= ~1
                if count >= 0x3FF { status |= 2 } // full
            } else {
                status &= ~2
            }
            if status == 0 { interruptRequested = false }
        } else if offset >= 0x800, ![1, 2, 5, 7, 0x0A].contains(offset - 0x800) {
            registers[(offset - 0x800) & 0x7FF] = value
        }
    }

    /// The DFAC's volume steps, 3 dB apart below full and silent at 0 (MAME dfac.cpp).
    static let attenuation: [Float] = [0, 0.126, 0.178, 0.251, 0.355, 0.501, 0.708, 1]

    /// One sample period. `volume` is 0 to 7, the DFAC's attenuator, which the Egret sets.
    public mutating func sample(volume: Int = 7) {
        var level: Float = 0
        if count > 0 {
            level = Float(Int8(bitPattern: fifo[readIndex] ^ 0x80)) / 128 * Self.attenuation[volume & 7]
            readIndex = (readIndex + 1) & 0x3FF
            count -= 1
        }
        if count < 0x200 {
            status |= 1
            interruptRequested = true
        } else {
            status &= ~1
        }
        if count == 0 { status |= 2 } else { status &= ~2 }
        if samples.count < 8192 { samples.append(level) }
    }

    public mutating func drain() -> [Float] {
        defer { samples.removeAll(keepingCapacity: true) }
        return samples
    }
}

/// Memory and I/O as the Eagle decodes them, on address bits 31 and 23–0 (MAME global
/// mask $80FFFFFF): RAM below $A00000, ROM at $A00000, devices from $F00000. The banks
/// are 2 MiB soldered, always at $800000, and 8 MiB of SIMMs; the pseudo-VIA's
/// configuration register places them, as in MAME's v8_device::ram_size. Addresses nothing
/// answers read 0 and take writes without effect, as in MAME; there are no bus errors.
public struct ClassicIIBus: M68KBus {
    public static let romSize = 512 * 1024
    public static let ramSize = 10 * 1024 * 1024
    /// MACCLASSIC_SCSI_TRACE=1 logs NCR 5380 register traffic (bring-up diagnostic).
    static let traceSCSI = ProcessInfo.processInfo.environment["MACCLASSIC_SCSI_TRACE"] != nil
    static let megabyte = 1024 * 1024
    public static let screenWidth = 512
    public static let screenHeight = 342
    /// The screen's place in the soldered bank (MAME eagle_device::screen_update).
    static let screenOffset = 0x1F9A80

    public private(set) var ram = [UInt8](repeating: 0, count: ramSize)
    public let rom: [UInt8]
    public var overlayEnabled = true
    /// The pseudo-VIA's RAM configuration register.
    public private(set) var configuration: UInt8 = 0
    /// VIA1: PA reads $93 (Eagle's ID with diagnostics off); PB3 is the Egret's
    /// transceiver session, PB4 VIA full, PB5 system session; CA1 the 60.15 Hz tick.
    public var via = VIA6522()
    public var egret = Egret()
    /// Registers as in MAME's pseudovia: 2 slot interrupts (bit 6 the vertical blank, low
    /// when pending), 3 flags, $12 slot enables, $13 enables.
    public private(set) var pseudoVIA = [UInt8](repeating: 0, count: 32)
    public var sound = EagleSound()
    public var scsi = NCR53C80()
    public var scc = SCC8530(permissive: true)
    public var swim = SWIM()
    public var floppies = [FloppyPort](repeating: FloppyPort(), count: FloppyPort.driveCount)
    public private(set) var hasFloppyDrive = false
    private var videoRAM = [UInt8](repeating: 0, count: 0x80000)
    private var soundClock = 0
    private var blankTicks = 0

    /// MAME's patch for a fault in this ROM: a jump through a table indexed past its end
    /// (taken with 32-bit addressing on) becomes RTS, and the checksum is corrected.
    static func prepareROM(_ original: [UInt8]) -> [UInt8] {
        var rom = original
        if rom.prefix(4).elementsEqual([0x31, 0x93, 0x67, 0x0E]), rom[0x43B6E] == 0x4E, rom[0x43B6F] == 0xFB {
            rom[0x43B6F] = 0x75
            rom[2] = 0x66
            rom[3] = 0x88
        }
        return rom
    }

    public init(rom: [UInt8]) throws {
        guard rom.count == Self.romSize else { throw ClassicIIBusError.invalidROMSize(rom.count) }
        var prepared = Self.prepareROM(rom)
        hasFloppyDrive = FloppyDriver.install(in: &prepared)
        self.rom = prepared
        scsi.cdrom = SCSICDROM()
        resetDevices()
    }

    public var interruptLevel: Int {
        pseudoVIA[3] & 0x80 != 0 ? 2 : via.interruptRequested ? 1 : 0
    }

    public func packedFramebuffer() -> PackedFramebuffer {
        let count = Self.screenWidth * Self.screenHeight / 8
        var palette = [UInt32](repeating: 0, count: 256)
        palette[0] = 0xFFFFFF
        return PackedFramebuffer(width: Self.screenWidth, height: Self.screenHeight, rowBytes: Self.screenWidth / 8,
                                 bitsPerPixel: 1, bytes: Array(ram[Self.screenOffset..<(Self.screenOffset + count)]), palette: palette)
    }

    /// One VIA E clock.
    public mutating func tick() {
        via.tick()
        egret.tick(via: &via)
        swim.advance(10)
        scc.advance(10)
        soundClock += 370
        if soundClock >= MacintoshClassicII.viaTicksPerFrame {
            soundClock -= MacintoshClassicII.viaTicksPerFrame
            sound.sample(volume: Int(egret.soundControl >> 5))
            updateSoundInterrupt()
        }
        if blankTicks > 0 {
            blankTicks -= 1
            if blankTicks == 0 {
                pseudoVIA[2] |= 0x40
                recalculateInterrupts()
            }
        }
    }

    /// The start of the vertical blank: VIA1 CA1 pulses and the pseudo-VIA's slot
    /// interrupt bit 6 goes low for the 28 lines of the blank.
    public mutating func frameTick() {
        via.setLine(.ca1, high: false)
        via.setLine(.ca1, high: true)
        pseudoVIA[2] &= ~0x40
        blankTicks = 28 * 704 / 20
        recalculateInterrupts()
    }

    private mutating func updateSoundInterrupt() {
        let pending = pseudoVIA[3] & 0x10 != 0
        guard pending != sound.interruptRequested else { return }
        if sound.interruptRequested { pseudoVIA[3] |= 0x10 } else { pseudoVIA[3] &= ~0x10 }
        recalculateInterrupts()
    }

    private mutating func recalculateInterrupts() {
        if ~pseudoVIA[2] & 0x78 & pseudoVIA[0x12] != 0 { pseudoVIA[3] |= 2 } else { pseudoVIA[3] &= ~2 }
        let flags = pseudoVIA[3] & pseudoVIA[0x13] & 0x1B
        if flags != 0 { pseudoVIA[3] = flags | 0x80 } else { pseudoVIA[3] &= ~0x80 }
    }

    private func readPseudoVIA(_ offset: Int) -> UInt8 {
        let register = offset & 0x13
        switch register {
        case 0: return 0
        case 1: return configuration | 0x04
        case 0x10: return pseudoVIA[register] & ~0x38
        case 0x12, 0x13: return pseudoVIA[register] & ~0x80
        default: return pseudoVIA[register]
        }
    }

    private mutating func writePseudoVIA(_ value: UInt8, to offset: Int) {
        guard offset >> 9 != 1 else { return }
        let register = offset & 0x1F
        switch register {
        case 1:
            configuration = value
            if Egret.trace { print(String(format: "Eagle RAM configuration $%02X", value)) }
        case 2: pseudoVIA[2] |= value & 0x40
        case 3: pseudoVIA[3] &= ~(value & 0x6F) // the sound interrupt is a level, not acknowledged here
        case 0x10: pseudoVIA[register] = value
        case 0x12, 0x13:
            if value & 0x80 != 0 { pseudoVIA[register] |= value & 0x7F } else { pseudoVIA[register] &= ~(value & 0x7F) }
        default: return
        }
        recalculateInterrupts()
    }

    /// Where an address below $A00000 lies in `ram`: the soldered bank first, the SIMMs
    /// from 2 MiB. Nil where no bank answers.
    func ramIndex(_ address: UInt32) -> Int? {
        let address = Int(address)
        if address >= 8 * Self.megabyte { return address - 8 * Self.megabyte }
        let code = Int(configuration >> 6)
        let board = [0, 2, 4, 8][code] * Self.megabyte
        if code != 3 {
            let size = (configuration & 0x20 != 0 ? 2 : 4) * Self.megabyte
            if address >= board && address < board + size { return address - board }
        }
        return code != 0 ? 2 * Self.megabyte + address : nil
    }

    public mutating func readByte(at address: UInt32) throws -> UInt8 {
        guard address & 0x8000_0000 == 0 else { return 0 }
        let address = address & 0x00FF_FFFF
        switch address {
        case 0..<0xA00000:
            if overlayEnabled { return address < 0x100000 && address < UInt32(Self.romSize) ? rom[Int(address)] : 0 }
            return ramIndex(address).map { ram[$0] } ?? 0
        case 0xA00000..<0xB00000:
            overlayEnabled = false
            let offset = Int(address - 0xA00000)
            return offset < Self.romSize ? rom[offset] : 0
        case 0xF00000..<0xF02000:
            return via.read(MacintoshBus.viaRegister(address))
        case 0xF04000..<0xF06000:
            guard address & 1 == 0 else { return 0 }
            let channel: SCC8530.Channel = address & 2 == 0 ? .b : .a
            return address & 4 == 0 ? scc.readControl(channel: channel) : scc.readData(channel: channel)
        case 0xF06000..<0xF08000, 0xF12000..<0xF14000:
            return try scsi.readDMA()
        case 0xF10000..<0xF12000:
            guard address & 1 == 0 else { return 0 }
            let register = NCR53C80.Register(rawValue: Int((address >> 4) & 7))!
            let value = address & 0x200 != 0 && register == .inputData ? try scsi.readDMA() : scsi.read(register)
            if Self.traceSCSI { print(String(format: "5380 R %06X %d = %02X", address, register.rawValue, value)) }
            return value
        case 0xF14000..<0xF16000:
            defer { updateSoundInterrupt() }
            return sound.read(Int(address - 0xF14000))
        case 0xF16000..<0xF18000:
            return address & 1 == 0 ? try swim.read(UInt8((address >> 9) & 15)) : 0
        case 0xF26000..<0xF28000:
            return readPseudoVIA(Int(address - 0xF26000))
        case 0xF38000..<(0xF38000 + FloppyPort.spacing * UInt32(FloppyPort.driveCount)):
            let register = address - 0xF38000
            return floppies[Int(register / FloppyPort.spacing)].read(Int(register % FloppyPort.spacing))
        case 0xF40000..<0xFC0000:
            return videoRAM[Int(address - 0xF40000)]
        default:
            return 0
        }
    }

    public mutating func writeByte(_ value: UInt8, at address: UInt32) throws {
        guard address & 0x8000_0000 == 0 else { return }
        let address = address & 0x00FF_FFFF
        switch address {
        case 0..<0xA00000:
            if !overlayEnabled, let index = ramIndex(address) { ram[index] = value }
        case 0xF00000..<0xF02000:
            let register = MacintoshBus.viaRegister(address)
            via.write(value, to: register)
            if register == .orb || register == .ddrb {
                egret.lines(portB: via.outputB & via.directionB, via: &via)
            }
        case 0xF04000..<0xF06000:
            guard address & 1 == 0 else { return }
            let channel: SCC8530.Channel = address & 2 == 0 ? .b : .a
            if address & 4 == 0 { try scc.writeControl(value, channel: channel) } else { try scc.writeData(value, channel: channel) }
        case 0xF06000..<0xF08000, 0xF12000..<0xF14000:
            try scsi.writeDMA(value)
        case 0xF10000..<0xF12000:
            guard address & 1 == 0 else { return }
            let register = NCR53C80.Register(rawValue: Int((address >> 4) & 7))!
            if Self.traceSCSI { print(String(format: "5380 W %06X %d = %02X", address, register.rawValue, value)) }
            if address & 0x200 != 0 && register == .data { try scsi.writeDMA(value) } else { try scsi.write(value, to: register) }
        case 0xF14000..<0xF16000:
            sound.write(value, to: Int(address - 0xF14000))
            updateSoundInterrupt()
        case 0xF16000..<0xF18000:
            try swim.write(value, to: UInt8((address >> 9) & 15))
        case 0xF26000..<0xF28000:
            writePseudoVIA(value, to: Int(address - 0xF26000))
        case 0xF38000..<(0xF38000 + FloppyPort.spacing * UInt32(FloppyPort.driveCount)):
            let register = address - 0xF38000
            floppies[Int(register / FloppyPort.spacing)].write(value, to: Int(register % FloppyPort.spacing))
        case 0xF40000..<0xFC0000:
            videoRAM[Int(address - 0xF40000)] = value
        default:
            break
        }
    }

    /// The VIA answers once for a word, with its register in both bytes; the SWIM takes a
    /// word's low byte.
    public mutating func readWord(at address: UInt32) throws -> UInt16 {
        if (0xF00000..<0xF02000).contains(address & 0x80FF_FFFF) {
            let value = UInt16(try readByte(at: address))
            return value << 8 | value
        }
        return UInt16(try readByte(at: address)) << 8 | UInt16(try readByte(at: address &+ 1))
    }

    public mutating func readLong(at address: UInt32) throws -> UInt32 {
        UInt32(try readWord(at: address)) << 16 | UInt32(try readWord(at: address &+ 2))
    }

    public mutating func writeWord(_ value: UInt16, at address: UInt32) throws {
        let masked = address & 0x80FF_FFFF
        if (0xF00000..<0xF02000).contains(masked) { return try writeByte(UInt8(value >> 8), at: address) }
        if (0xF16000..<0xF18000).contains(masked) { return try writeByte(UInt8(truncatingIfNeeded: value), at: address) }
        try writeByte(UInt8(value >> 8), at: address)
        try writeByte(UInt8(truncatingIfNeeded: value), at: address &+ 1)
    }

    public mutating func writeLong(_ value: UInt32, at address: UInt32) throws {
        try writeWord(UInt16(value >> 16), at: address)
        try writeWord(UInt16(truncatingIfNeeded: value), at: address &+ 2)
    }

    public mutating func resetDevices() {
        via.reset()
        via.inputA = 0x93
        via.inputB = 0x08
        egret.reset(via: &via)
        pseudoVIA = [UInt8](repeating: 0, count: 32)
        pseudoVIA[2] = 0x7F
        pseudoVIA[3] = 0x1B
        blankTicks = 0
        sound.reset()
        scsi.reset()
        scc.reset()
        swim.reset()
        for drive in floppies.indices { floppies[drive].reset() }
    }
}
