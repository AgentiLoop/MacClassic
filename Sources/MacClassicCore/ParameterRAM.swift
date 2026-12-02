/// Battery-backed settings only; the clock is seeded from host time at power-on.
extension MacintoshClassic {
    public var parameterRAM: [UInt8] {
        get { (0..<256).map { bus.rtc[pram: $0] } }
        set {
            guard newValue.count == 256 else { return }
            for (address, byte) in newValue.enumerated() { bus.rtc[pram: address] = byte }
        }
    }
}

extension Quadra700 {
    public var parameterRAM: [UInt8] {
        get { (0..<256).map { bus.rtc[pram: $0] } }
        set {
            guard newValue.count == 256 else { return }
            for (address, byte) in newValue.enumerated() { bus.rtc[pram: address] = byte }
        }
    }
}
