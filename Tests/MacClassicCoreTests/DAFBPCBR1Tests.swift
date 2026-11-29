import Testing
@testable import MacClassicCore

/// The ROM DAFB driver writes $C0 to AC842a PCBR1 (address register 1) after setting the
/// millions mode; that must leave the 32-bit pixel bus control in place.
@Test func dafbPCBR1WriteKeepsPixelControl() {
    var dafb = DAFB()
    func long(_ value: UInt32, _ offset: Int) {
        for byte in 0..<4 { dafb.write(UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * byte)), to: offset + byte) }
    }
    long(0, 0x200)
    long(0xDC, 0x220)
    #expect(dafb.bitsPerPixel == 32)
    long(1, 0x200)
    long(0xC0, 0x220)
    #expect(dafb.pixelControl == 0xDC && dafb.bitsPerPixel == 32)
}
