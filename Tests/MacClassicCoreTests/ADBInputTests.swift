import Testing
import MacClassicCore

private struct InputBus {
    var adb = ADBTransceiver()
    var via = VIA6522()

    mutating func command(_ byte: UInt8) {
        adb.select(3)
        via.write(0x1C, to: .acr)
        via.write(byte, to: .sr)
        adb.select(0)
        adb.advance(ADBTransceiver.byteClocks, via: &via)
        #expect(via.read(.sr) == byte)
    }

    mutating func read(_ state: UInt8) -> UInt8 {
        via.write(0x0C, to: .acr)
        adb.select(state)
        adb.advance(ADBTransceiver.byteClocks, via: &via)
        return via.read(.sr)
    }

    mutating func talk(_ command: UInt8) -> [UInt8] {
        self.command(command)
        let first = read(1)
        guard adb.statusHigh else { adb.select(3); return [] }
        let second = read(2)
        #expect(adb.statusHigh)
        #expect(read(1) == 0xFF)
        #expect(!adb.statusHigh)
        adb.select(3)
        return [first, second]
    }

    mutating func listen(_ command: UInt8, _ bytes: [UInt8]) {
        self.command(command)
        for (index, byte) in bytes.enumerated() {
            via.write(byte, to: .sr)
            adb.select(index & 1 == 0 ? 1 : 2)
            adb.advance(ADBTransceiver.byteClocks, via: &via)
            _ = via.read(.sr)
        }
        adb.select(3)
    }
}

@Test func adbInputDiscoveryAndAddressMoves() {
    var bus = InputBus()
    #expect(bus.talk(0x2F) == [0x62, 1])
    #expect(bus.talk(0x3F) == [0x63, 1])
    #expect(bus.talk(0x4F).isEmpty)
    bus.listen(0x2B, [0x65, 0xFE])
    #expect(bus.adb.keyboardAddress == 5)
    #expect(bus.talk(0x2F).isEmpty)
    #expect(bus.talk(0x5F) == [0x65, 1])
    bus.listen(0x3B, [0x66, 0xFE])
    #expect(bus.adb.mouseAddress == 6)
    #expect(bus.talk(0x6F) == [0x66, 1])
    bus.listen(0x5B, [0x67, 2]) // Unsupported handler leaves device unchanged.
    #expect(bus.adb.keyboardAddress == 5)
    bus.command(0)
    #expect(bus.talk(0x2F) == [0x62, 1])
    #expect(bus.talk(0x3F) == [0x63, 1])
}

@Test func adbInputKeyOrderRepeatAndRelease() {
    var bus = InputBus()
    bus.adb.key(0x37, down: true)
    bus.adb.key(0x24, down: true)
    bus.adb.key(0x24, down: true)
    #expect(bus.talk(0x2C) == [0x37, 0x24])
    #expect(bus.talk(0x2C).isEmpty)
    bus.adb.key(0x24, down: false)
    bus.adb.key(0x24, down: false)
    #expect(bus.talk(0x2C) == [0xA4, 0xFF])
    bus.adb.releaseInput()
    #expect(bus.talk(0x2C) == [0xB7, 0xFF])
    bus.adb.releaseInput()
    #expect(bus.talk(0x2C).isEmpty)
}

@Test func adbInputMouseResidualsAndButtonOrdering() {
    var bus = InputBus()
    bus.adb.mouse(dx: 130, dy: -129, down: false)
    bus.adb.mouse(dx: 0, dy: 0, down: true)
    bus.adb.mouse(dx: 2, dy: 1, down: true)
    bus.adb.releaseInput()
    #expect(bus.talk(0x3C) == [0xC0, 0xBF])
    #expect(bus.talk(0x3C) == [0xC0, 0xBF])
    #expect(bus.talk(0x3C) == [0xFF, 0x84])
    #expect(bus.talk(0x3C) == [0x01, 0x82])
    #expect(bus.talk(0x3C) == [0x80, 0x80])
    #expect(bus.talk(0x3C).isEmpty)
}

@Test func adbInputFlushAndReset() {
    var bus = InputBus()
    bus.adb.key(0, down: true)
    bus.adb.mouse(dx: 1, dy: 1, down: true)
    bus.command(0x21)
    #expect(bus.talk(0x2C).isEmpty)
    #expect(bus.talk(0x3C) == [1, 0x81])
    bus.adb.releaseInput()
    #expect(bus.talk(0x2C) == [0x80, 0xFF])
    bus.command(0x31)
    #expect(bus.talk(0x3C).isEmpty)
    bus.adb.key(1, down: true)
    bus.adb.mouse(dx: -1, dy: -1, down: true)
    bus.command(0)
    #expect(bus.talk(0x2C).isEmpty)
    #expect(bus.talk(0x3C).isEmpty)
    bus.adb.key(1, down: true)
    #expect(bus.talk(0x2C) == [1, 0xFF])
}

@Test func adbInputIdleWakeForOtherDevice() {
    var bus = InputBus()
    #expect(bus.talk(0x3C).isEmpty)
    bus.via.write(0x84, to: .ier)
    bus.adb.key(0x24, down: true)
    bus.adb.advance(130240 + ADBTransceiver.byteClocks, via: &bus.via)
    #expect(bus.via.interruptRequested)
    #expect(bus.via.read(.sr) == 0xFF)
    #expect(bus.adb.statusHigh)
    #expect(bus.read(1) == 0xFF) // Last polled mouse still has no data.
    #expect(!bus.adb.statusHigh)
    #expect(bus.talk(0x2C) == [0x24, 0xFF])
}

@Test func adbInputDisabledServiceStillAllowsExplicitTalk() {
    var bus = InputBus()
    bus.listen(0x2B, [0x42, 0])
    #expect(bus.talk(0x2F) == [0x42, 1])
    #expect(bus.talk(0x3C).isEmpty)
    bus.adb.key(0, down: true)
    bus.adb.advance(1_000_000, via: &bus.via)
    #expect(bus.via.interruptFlags & 4 == 0)
    #expect(bus.talk(0x2C) == [0, 0xFF])
}
