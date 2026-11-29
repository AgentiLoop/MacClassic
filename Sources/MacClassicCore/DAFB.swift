/// DAFB on-board video for the Quadra 700: 2 MB VRAM at $F9000000, registers at $F9800000.
/// Register semantics follow MAME src/mame/apple/dafb.cpp (dafb_base/dafb_device: dafb_r/w,
/// swatch_r/w, ramdac_r/w, clockgen_w, screen_update, read_monitor_sense), retrieved
/// November 28, 2026; not hardware-verified. Registers are 32-bit with 12 valid bits; byte
/// accesses are assembled into longs and a write takes effect on its lowest byte (offset 3).
/// 2 MB VRAM is what 24-bit "millions of colors" needs at 640×480 (1,228,800 bytes at 4 bytes
/// per pixel exceeds 1 MB). The default monitor is Hi-Res 640×480 (sense 6).
public struct DAFB: Equatable, Sendable {
    public static let vramBase: UInt32 = 0xF900_0000
    public static let vramSize = 2 * 1024 * 1024
    /// Emulator extension: the 1024x768 ROM patch adds a millions-of-colors mode that needs
    /// 3 MB (4096-byte rows), so that monitor gets 4 MB, double the real DAFB maximum.
    public static let extendedVRAMSize = 4 * 1024 * 1024
    public var vramCapacity: Int { monitor == .rgb1024x768 ? Self.extendedVRAMSize : Self.vramSize }
    public static let registerBase: UInt32 = 0xF980_0000
    public static let monitorSense: UInt8 = 6
    public enum Monitor: Sendable {
        /// 1024x768 uses the Quadra700 in-memory ROM extension, not a stock monitor ID.
        case hiRes640x480, rgb1024x768
    }
    public var monitor: Monitor = .hiRes640x480

    public private(set) var vram = [UInt8](repeating: 0, count: extendedVRAMSize)
    public private(set) var base: UInt32 = 0
    public private(set) var stride: UInt32 = 1024
    public private(set) var config: UInt32 = 0
    private var timingControl: UInt32 = 0
    private var blockControl: UInt32 = 0
    private var monitorID: UInt8 = 0
    private var test: UInt32 = 0
    private var scsiControl: [UInt32] = [0, 0]
    public private(set) var swatchMode: UInt32 = 1
    private var interruptEnable: UInt32 = 0
    private var interruptStatus: UInt32 = 0
    private var cursorLine: UInt32 = 0
    private var animationLine: UInt32 = 0
    private var swatchTest: UInt32 = 0
    public private(set) var horizontal = [UInt32](repeating: 0, count: 10)
    public private(set) var vertical = [UInt32](repeating: 0, count: 7)
    /// 256 RGB entries.
    public private(set) var palette = [UInt32](repeating: 0, count: 256)
    private var paletteAddress: UInt8 = 0
    private var paletteIndex = 0
    public private(set) var pixelControl: UInt32 = 0
    private var clockRegisters = [UInt8](repeating: 0, count: 16)
    private var writeLatch: UInt32 = 0
    /// 53C96 DRQ inputs, reported in bit 9 of the Turbo SCSI control registers.
    public var scsiDRQ = [false, false]

    public init() {}

    public var interruptRequested: Bool { interruptStatus != 0 }
    /// Bits per pixel from the AC842 pixel bus control (1, 2, 4, 8, AC842a 16, or 32 for 24-bit).
    public var bitsPerPixel: Int {
        // Emulator extension for the 1024x768 monitor: the ROM's 16-bit mode programs pixel
        // bus control $BE, x555 on a Quadra 950's AC842a once its PCBR1 holds $C0 (MAME
        // dafb_q950_device). The Quadra 700's AC842 has no 16-bit mode and the System's DAFB
        // driver never writes PCBR1 here, so take bits 1-4 all set as x555 directly.
        if monitor == .rgb1024x768 && pixelControl & 0x1E == 0x1E { return 16 }
        switch pixelControl & 0x1C {
        case 0x08: return 2
        case 0x10: return 4
        case 0x18: return 8
        case 0x1C: return 32
        default: return 1
        }
    }
    public var displayEnabled: Bool { swatchMode & 1 == 0 }
    /// Active width/height from the Swatch timing (no convolution/interlace adjustments
    /// beyond MAME's clock divider rule).
    public var width: Int {
        let active = Int(horizontal[8]) - Int(horizontal[7])
        if monitor == .rgb1024x768, active > 0 { return 1024 }
        let divider = 1 << Int((pixelControl & 0x60) >> 5)
        if config & 8 != 0 { return max(0, active / divider - 23) }
        return max(0, active * divider)
    }
    public var height: Int {
        let lines = (Int(vertical[5]) >> 1) - (Int(vertical[4]) >> 1)
        if monitor == .rgb1024x768, lines > 0 { return 768 }
        return max(0, config & 4 != 0 ? lines << 1 : lines)
    }
    public var rowBytes: Int { config & 8 != 0 ? 1024 : Int(stride) }

    /// Once per frame: raises the vertical-blank (Swatch register 4 bit 0) and cursor
    /// scanline (bit 2) interrupts when enabled. Both fire at frame granularity here.
    public mutating func verticalBlank() {
        if interruptEnable & 1 != 0 { interruptStatus |= 1 }
        if interruptEnable & 4 != 0 { interruptStatus |= 4 }
    }

    // MARK: VRAM

    public func readVRAM(_ offset: Int) -> UInt8 { offset >= 0 && offset < vramCapacity ? vram[offset] : 0 }
    public mutating func writeVRAM(_ value: UInt8, at offset: Int) {
        if offset >= 0 && offset < vramCapacity { vram[offset] = value }
    }

    // MARK: Registers (offset relative to $F9800000, 0–$3FF)

    public mutating func read(_ offset: Int) -> UInt8 {
        let register = offset & ~3
        let value: UInt32
        switch register {
        case 0x000..<0x100: value = dafbRead(register)
        case 0x100..<0x200: value = swatchRead(register - 0x100)
        case 0x200..<0x300: value = ramdacRead(register - 0x200, sideEffects: offset & 3 == 3)
        default: value = 0
        }
        return UInt8(truncatingIfNeeded: value >> UInt32(8 * (3 - offset & 3)))
    }

    public mutating func write(_ value: UInt8, to offset: Int) {
        if (0x300..<0x400).contains(offset) {
            clockgenWrite(value, offset: offset - 0x300)
            return
        }
        let shift = UInt32(8 * (3 - offset & 3))
        writeLatch = (writeLatch & ~(0xFF << shift)) | UInt32(value) << shift
        guard offset & 3 == 3 else { return }
        let register = offset & ~3
        let data = writeLatch
        writeLatch = 0
        switch register {
        case 0x000..<0x100: dafbWrite(register, data & 0xFFF)
        case 0x100..<0x200: swatchWrite(register - 0x100, data & 0xFFF)
        case 0x200..<0x300: ramdacWrite(register - 0x200, data)
        default: break
        }
    }

    private func dafbRead(_ register: Int) -> UInt32 {
        switch register {
        case 0x00: return (base >> 9) & 0xFFF
        case 0x04: return (base >> 5) & 0xF
        case 0x08: return stride >> 2
        case 0x0C: return timingControl
        case 0x10: return config
        case 0x1C: return UInt32(monitorSenseLines())
        case 0x24: return scsiControl[0] | (scsiDRQ[0] ? 0x200 : 0)
        case 0x28: return scsiControl[1] | (scsiDRQ[1] ? 0x200 : 0)
        case 0x2C: return (test & 0x1FF) | 1 << 9 // DAFB version 1
        default: return 0
        }
    }

    private mutating func dafbWrite(_ register: Int, _ data: UInt32) {
        switch register {
        case 0x00: base = (base & 0x1E0) | (data & 0xFFF) << 9
        case 0x04: base = (base & ~0x1E0) | (data & 0xF) << 5
        case 0x08: stride = data << 2
        case 0x0C: timingControl = data
        case 0x10: config = data
        case 0x14: blockControl = data
        case 0x1C: monitorID = UInt8(data & 7) ^ 7
        case 0x24: scsiControl[0] = data
        case 0x28: scsiControl[1] = data
        case 0x2C: test = data
        default: break
        }
    }

    /// The experimental mode reuses the 1152x870 color two-page timings and stride;
    /// its ROM PixMap bounds and visible raster are reduced to 1024x768.
    private func monitorSenseLines() -> UInt8 {
        monitor == .rgb1024x768 ? 7 : Self.monitorSense ^ 7
    }

    private mutating func swatchRead(_ register: Int) -> UInt32 {
        switch register {
        case 0x08: return interruptStatus
        case 0x0C: interruptStatus &= ~4
        case 0x14: interruptStatus &= ~1
        case 0x20: return swatchTest
        case 0x24...0x48: return horizontal[(register - 0x24) >> 2]
        case 0x4C...0x64: return vertical[(register - 0x4C) >> 2]
        default: break
        }
        return 0
    }

    private mutating func swatchWrite(_ register: Int, _ data: UInt32) {
        switch register {
        case 0x00: swatchMode = data
        case 0x04:
            interruptEnable = data
            if data & 1 == 0 { interruptStatus &= ~1 }
            if data & 4 == 0 { interruptStatus &= ~4 }
        case 0x0C: interruptStatus &= ~4
        case 0x14: interruptStatus &= ~1
        case 0x18: cursorLine = data
        case 0x1C: animationLine = data
        case 0x20: swatchTest = data
        case 0x24...0x48: horizontal[(register - 0x24) >> 2] = data
        case 0x4C...0x64: vertical[(register - 0x4C) >> 2] = data
        default: break
        }
    }

    private mutating func ramdacRead(_ register: Int, sideEffects: Bool) -> UInt32 {
        switch register {
        case 0x00:
            if sideEffects { paletteIndex = 0 }
            return UInt32(paletteAddress)
        case 0x10:
            let entry = palette[Int(paletteAddress)]
            let index = paletteIndex
            if sideEffects { paletteIndex += 1 }
            return index < 3 ? (entry >> UInt32(16 - 8 * index)) & 0xFF : 0
        case 0x20: return pixelControl
        default: return 0
        }
    }

    private mutating func ramdacWrite(_ register: Int, _ data: UInt32) {
        switch register {
        case 0x00:
            paletteAddress = UInt8(truncatingIfNeeded: data)
            paletteIndex = 0
        case 0x10:
            let shift = UInt32(16 - 8 * paletteIndex)
            let address = Int(paletteAddress)
            palette[address] = (palette[address] & ~(0xFF << shift)) | (data & 0xFF) << shift
            paletteIndex += 1
            if paletteIndex == 3 {
                paletteIndex = 0
                paletteAddress &+= 1
            }
        // The DAFB drivers select AC842a PCBR1 by writing 1 to the address register first
        // (ROM driver for mode index 4, after programming the depth), so that write must not
        // replace the pixel bus control: it reset millions of colors to 1 bit at startup.
        case 0x20 where paletteAddress == 1: break
        case 0x20: pixelControl = data
        default: break
        }
    }

    private mutating func clockgenWrite(_ value: UInt8, offset: Int) {
        guard offset & 3 == 3 else { return }
        clockRegisters[(offset >> 4) & 15] = value & 0xF
    }

    /// The visible frame as R, G, B, 255 bytes (`width * 4` per row) written into `buffer`,
    /// which is resized only when the geometry changes. Same pixels as `frame()`, without
    /// allocating a pixel array or range-checking every VRAM access through `readVRAM`.
    public func renderRGBA(into buffer: inout [UInt8]) -> (width: Int, height: Int) {
        let width = min(width, 2048), height = min(height, 2048)
        guard displayEnabled, width > 0, height > 0 else { return (0, 0) }
        if buffer.count != width * height * 4 { buffer = [UInt8](repeating: 255, count: width * height * 4) }
        let bits = bitsPerPixel, start = Int(base), row = rowBytes, capacity = vramCapacity
        vram.withUnsafeBufferPointer { vram in
            palette.withUnsafeBufferPointer { palette in
                buffer.withUnsafeMutableBufferPointer { out in
                    func byte(_ offset: Int) -> UInt32 { offset < capacity ? UInt32(vram[offset]) : 0 }
                    var o = 0
                    for y in 0..<height {
                        let line = start + y * row
                        for x in 0..<width {
                            let color: UInt32
                            if bits == 32 {
                                let p = line + x * 4
                                color = byte(p + 1) << 16 | byte(p + 2) << 8 | byte(p + 3)
                            } else if bits == 16 {
                                let p = byte(line + x * 2) << 8 | byte(line + x * 2 + 1)
                                color = (p >> 10 & 0x1F) << 19 | (p >> 5 & 0x1F) << 11 | (p & 0x1F) << 3
                            } else {
                                let bit = x * bits
                                color = palette[Int(byte(line + bit / 8) >> UInt32(8 - bits - bit % 8)) & ((1 << bits) - 1)]
                            }
                            out[o] = UInt8(truncatingIfNeeded: color >> 16)
                            out[o + 1] = UInt8(truncatingIfNeeded: color >> 8)
                            out[o + 2] = UInt8(truncatingIfNeeded: color)
                            out[o + 3] = 255
                            o += 4
                        }
                    }
                }
            }
        }
        return (width, height)
    }

    /// Renders the visible frame as 0xRRGGBB pixels (MAME screen_update).
    public func frame() -> (width: Int, height: Int, pixels: [UInt32]) {
        let width = min(width, 2048), height = min(height, 2048)
        guard displayEnabled, width > 0, height > 0 else { return (0, 0, []) }
        var pixels = [UInt32](repeating: 0, count: width * height)
        let bits = bitsPerPixel
        let start = Int(base), row = rowBytes
        for y in 0..<height {
            let line = start + y * row
            for x in 0..<width {
                let color: UInt32
                if bits == 32 {
                    let o = line + x * 4
                    color = UInt32(readVRAM(o + 1)) << 16 | UInt32(readVRAM(o + 2)) << 8 | UInt32(readVRAM(o + 3))
                } else if bits == 16 {
                    let o = line + x * 2
                    let p = UInt32(readVRAM(o)) << 8 | UInt32(readVRAM(o + 1))
                    color = (p >> 10 & 0x1F) << 19 | (p >> 5 & 0x1F) << 11 | (p & 0x1F) << 3
                } else {
                    let bit = x * bits
                    let byte = readVRAM(line + bit / 8)
                    let index = Int(byte >> UInt8(8 - bits - bit % 8)) & ((1 << bits) - 1)
                    color = palette[index]
                }
                pixels[y * width + x] = color
            }
        }
        return (width, height, pixels)
    }
}
