/// 6522 Versatile Interface Adapter, clocked once per E clock by `tick()`.
/// On the Macintosh Classic, one E clock is ten CPU clocks. Timers decrement
/// through zero to $FFFF and flag underflow N+2 ticks after a high-byte write.
/// Timer 1 reloads its latch in one-shot mode too, without another interrupt.
/// External CB1 shifting samples input on rising edges and shifts output on
/// falling edges, raising a shift interrupt after eight bits in enabled modes.
/// Historical implementation reference: MAME src/devices/machine/6522via.cpp
/// (timer handlers, shift_in/shift_out, write_cb1); no source revision is recorded.
/// Not modelled yet: internally clocked shifting, timer 2 pulse counting on PB6,
/// PB7 output from timer 1, CA2/CB2 handshake output modes and port input latches.
public struct VIA6522: Equatable, Sendable {
    public enum Register: Int, Sendable {
        case orb = 0, ora, ddrb, ddra, t1cl, t1ch, t1ll, t1lh, t2cl, t2ch, sr, acr, pcr, ifr, ier, oraNoHandshake
    }

    public enum ControlLine: Sendable { case ca1, ca2, cb1, cb2 }

    public enum Interrupt {
        public static let ca2: UInt8 = 0x01
        public static let ca1: UInt8 = 0x02
        public static let shiftRegister: UInt8 = 0x04
        public static let cb2: UInt8 = 0x08
        public static let cb1: UInt8 = 0x10
        public static let timer2: UInt8 = 0x20
        public static let timer1: UInt8 = 0x40
    }

    public private(set) var outputA: UInt8 = 0
    public private(set) var outputB: UInt8 = 0
    public private(set) var directionA: UInt8 = 0
    public private(set) var directionB: UInt8 = 0
    /// Levels the machine drives onto pins configured as inputs.
    public var inputA: UInt8 = 0xFF
    public var inputB: UInt8 = 0xFF
    public private(set) var shiftRegister: UInt8 = 0
    /// Serial output latch, separate from the external CB2 input level.
    public private(set) var serialOutput = true
    private var shiftCounter = 8
    public private(set) var auxiliaryControl: UInt8 = 0
    public private(set) var peripheralControl: UInt8 = 0
    public private(set) var interruptEnable: UInt8 = 0
    private var flags: UInt8 = 0

    public private(set) var timer1Counter: UInt16 = 0
    public private(set) var timer1Latch: UInt16 = 0
    private var timer1Armed = false
    private var timer1Delay = false
    private var timer1Reload = false
    public private(set) var timer2Counter: UInt16 = 0
    private var timer2LatchLow: UInt8 = 0
    private var timer2Armed = false
    private var timer2Delay = false

    /// Control line levels (CA1, CA2, CB1, CB2); stored fields, not a dictionary, because
    /// the Quadra drives CB1 every VIA tick.
    private var ca1Line = true, ca2Line = true, cb1Line = true, cb2Line = true

    public init() {}

    /// IFR with bit 7 set while any enabled flag is set.
    public var interruptFlags: UInt8 { flags | (interruptRequested ? 0x80 : 0) }
    public var interruptRequested: Bool { flags & interruptEnable & 0x7F != 0 }
    /// Pin levels: outputs drive ORx, inputs come from the machine.
    public var portA: UInt8 { (outputA & directionA) | (inputA & ~directionA) }
    public var portB: UInt8 { (outputB & directionB) | (inputB & ~directionB) }

    /// The RES pin: clears ports, DDRs, ACR, PCR, IER and IFR and stops the timers'
    /// interrupts. Counters and latches keep their values.
    public mutating func reset() {
        outputA = 0; outputB = 0; directionA = 0; directionB = 0
        auxiliaryControl = 0; peripheralControl = 0; interruptEnable = 0; flags = 0
        timer1Armed = false; timer1Reload = false; timer1Delay = false
        timer2Armed = false; timer2Delay = false
        serialOutput = true
    }

    public mutating func read(_ register: Register) -> UInt8 {
        switch register {
        case .orb:
            clearPortFlags(Interrupt.cb1, Interrupt.cb2, control: peripheralControl >> 5)
            return portB
        case .ora:
            clearPortFlags(Interrupt.ca1, Interrupt.ca2, control: peripheralControl >> 1)
            return portA
        case .oraNoHandshake: return portA
        case .ddrb: return directionB
        case .ddra: return directionA
        case .t1cl:
            flags &= ~Interrupt.timer1
            return UInt8(truncatingIfNeeded: timer1Counter)
        case .t1ch: return UInt8(timer1Counter >> 8)
        case .t1ll: return UInt8(truncatingIfNeeded: timer1Latch)
        case .t1lh: return UInt8(timer1Latch >> 8)
        case .t2cl:
            flags &= ~Interrupt.timer2
            return UInt8(truncatingIfNeeded: timer2Counter)
        case .t2ch: return UInt8(timer2Counter >> 8)
        case .sr:
            if auxiliaryControl & 0x1C == 0x0C || auxiliaryControl & 0x1C == 0x1C {
                shiftCounter = 8
            }
            flags &= ~Interrupt.shiftRegister
            return shiftRegister
        case .acr: return auxiliaryControl
        case .pcr: return peripheralControl
        case .ifr: return interruptFlags
        case .ier: return interruptEnable | 0x80
        }
    }

    public mutating func write(_ value: UInt8, to register: Register) {
        switch register {
        case .orb:
            outputB = value
            clearPortFlags(Interrupt.cb1, Interrupt.cb2, control: peripheralControl >> 5)
        case .ora:
            outputA = value
            clearPortFlags(Interrupt.ca1, Interrupt.ca2, control: peripheralControl >> 1)
        case .oraNoHandshake: outputA = value
        case .ddrb: directionB = value
        case .ddra: directionA = value
        case .t1cl, .t1ll: timer1Latch = (timer1Latch & 0xFF00) | UInt16(value)
        case .t1lh:
            timer1Latch = (timer1Latch & 0x00FF) | UInt16(value) << 8
            flags &= ~Interrupt.timer1
        case .t1ch:
            timer1Latch = (timer1Latch & 0x00FF) | UInt16(value) << 8
            timer1Counter = timer1Latch
            flags &= ~Interrupt.timer1
            timer1Armed = true; timer1Delay = true; timer1Reload = false
        case .t2cl: timer2LatchLow = value
        case .t2ch:
            timer2Counter = UInt16(value) << 8 | UInt16(timer2LatchLow)
            flags &= ~Interrupt.timer2
            timer2Armed = true; timer2Delay = true
        case .sr:
            shiftRegister = value
            shiftCounter = 8
            flags &= ~Interrupt.shiftRegister
        case .acr:
            auxiliaryControl = value
            if [UInt8(0x04), 0x08, 0x0C].contains(value & 0x1C) { serialOutput = true }
        case .pcr: peripheralControl = value
        case .ifr: flags &= ~(value & 0x7F)
        case .ier:
            if value & 0x80 != 0 { interruptEnable |= value & 0x7F } else { interruptEnable &= ~(value & 0x7F) }
        }
    }

    /// One E clock.
    public mutating func tick() {
        if timer1Delay {
            timer1Delay = false
        } else if timer1Reload {
            timer1Reload = false
            timer1Counter = timer1Latch
        } else {
            timer1Counter &-= 1
            if timer1Counter == 0xFFFF {
                if timer1Armed { flags |= Interrupt.timer1 }
                if auxiliaryControl & 0x40 == 0 { timer1Armed = false }
                timer1Reload = true
            }
        }
        // ACR bit 5 set: timer 2 counts PB6 pulses, which are not modelled.
        guard auxiliaryControl & 0x20 == 0 else { return }
        if timer2Delay {
            timer2Delay = false
        } else {
            timer2Counter &-= 1
            if timer2Counter == 0xFFFF, timer2Armed {
                flags |= Interrupt.timer2
                timer2Armed = false
            }
        }
    }

    public mutating func tick(count: Int) {
        for _ in 0..<count { tick() }
    }

    /// Drives a control line. An active edge (PCR selects negative or positive) sets
    /// its flag; CA2/CB2 only when PCR configures them as inputs.
    public mutating func setLine(_ line: ControlLine, high: Bool) {
        let previous: Bool
        switch line {
        case .ca1: previous = ca1Line; ca1Line = high
        case .ca2: previous = ca2Line; ca2Line = high
        case .cb1: previous = cb1Line; cb1Line = high
        case .cb2: previous = cb2Line; cb2Line = high
        }
        guard previous != high else { return }
        let pcr = peripheralControl
        let (positiveEdge, isInput, flag): (Bool, Bool, UInt8)
        switch line {
        case .ca1: (positiveEdge, isInput, flag) = (pcr & 0x01 != 0, true, Interrupt.ca1)
        case .ca2: (positiveEdge, isInput, flag) = (pcr & 0x04 != 0, pcr & 0x08 == 0, Interrupt.ca2)
        case .cb1: (positiveEdge, isInput, flag) = (pcr & 0x10 != 0, true, Interrupt.cb1)
        case .cb2: (positiveEdge, isInput, flag) = (pcr & 0x40 != 0, pcr & 0x80 == 0, Interrupt.cb2)
        }
        if isInput && high == positiveEdge { flags |= flag }
        guard line == .cb1 else { return }
        let mode = auxiliaryControl & 0x1C
        if mode == 0x1C && !high {
            serialOutput = shiftRegister & 0x80 != 0
            shiftRegister = (shiftRegister << 1) | (serialOutput ? 1 : 0)
        } else if (mode == 0x0C || mode == 0) && high {
            // Disabled mode still samples CB2, but never raises a shift IRQ.
            shiftRegister = (shiftRegister << 1) | (cb2Line ? 1 : 0)
        } else {
            return
        }
        shiftCounter = (shiftCounter - 1) & 7
        if shiftCounter == 0 && mode != 0 { flags |= Interrupt.shiftRegister }
    }

    /// Accessing ORA/ORB clears CA1/CB1 and, unless PCR makes it "independent", CA2/CB2.
    private mutating func clearPortFlags(_ c1: UInt8, _ c2: UInt8, control: UInt8) {
        let independent = control & 0x05 == 0x01 // CA2/CB2 control 001 or 011
        flags &= ~(c1 | (independent ? 0 : c2))
    }
}
