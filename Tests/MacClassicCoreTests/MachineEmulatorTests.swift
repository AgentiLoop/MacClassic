import Foundation
import Testing
import MacClassicCore
@testable import Classic

private final class FinalFrameGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
}

private struct FinalizingMachine: EmulatedMachine {
    static let displayName = "Worker finalization test \(UUID().uuidString)"
    static let unitsPerSecond = 1000.0
    static let unitsPerFrame: UInt64 = 100
    static let unitsPerSlice: UInt64 = 1
    static let audioSampleRate = 22050.0
    static let audioChannels = 1
    let gate: FinalFrameGate
    var parameterRAM = [UInt8](repeating: 0x5A, count: 256)
    var elapsedUnits: UInt64 = 0
    var executedInstructions: UInt64 = 0
    var programCounter: UInt32 = 0x1234
    var isPoweredDown: Bool { false }
    var registerLines: [String] { [] }
    var floppyDrives = [FloppyPort]()
    var hasFloppyDrive: Bool { false }
    var cdromDrive: SCSICDROM?
    func hardDisk(id: Int) -> SCSIDisk? { nil }
    mutating func attachHardDisk(_ disk: SCSIDisk, id: Int) {}
    mutating func detachHardDisk(id: Int) -> SCSIDisk? { nil }
    mutating func reset() throws {
        programCounter = 0x5678
        parameterRAM[0] = 0xC3
    }
    mutating func advance(units: UInt64) throws {
        elapsedUnits += units
        executedInstructions += units
    }
    mutating func drainAudio() -> [Float] { [] }
    func framebuffer() -> PackedFramebuffer {
        gate.entered.signal()
        _ = gate.release.wait(timeout: .now() + 10)
        return PackedFramebuffer(width: 8, height: 1, rowBytes: 1, bitsPerPixel: 1,
                                 bytes: [parameterRAM[0]], palette: [UInt32](repeating: 0, count: 256))
    }
    mutating func key(_ code: UInt8, down: Bool) {}
    mutating func mouse(dx: Int, dy: Int, down: Bool) {}
    mutating func releaseInput() {}
    func saveScreen(to path: String) throws {}
}

@Test func workerRemainsActiveUntilFinalStateIsPublished() throws {
    let gate = FinalFrameGate()
    let pramKey = "PRAM.\(FinalizingMachine.displayName)"
    let engine = MachineEmulator(machine: FinalizingMachine(gate: gate), limit: 0, turbo: true)
    defer {
        gate.release.signal()
        gate.release.signal()
        _ = engine.stopAndWait()
        UserDefaults.standard.removeObject(forKey: pramKey)
    }
    engine.start()
    try #require(gate.entered.wait(timeout: .now() + 5) == .success)
    // Final scanout is still reading machine state. It must not be exposed as idle
    // to callers that apply media commands directly when isActive becomes false.
    #expect(engine.isActive)
    #expect(engine.collect().reason == nil)
    // This arrives after the first final queue drain. It must neither mutate
    // the machine concurrently nor remain stranded in the stopped input queue.
    engine.apply(.reset)
    gate.release.signal()
    try #require(gate.entered.wait(timeout: .now() + 5) == .success)
    #expect(engine.isActive)
    gate.release.signal()
    try #require(engine.stopAndWait())
    #expect(!engine.isActive)
    let output = engine.collect()
    #expect(output.reason == "instruction limit reached")
    #expect(output.pc == 0x5678)
    #expect(output.video?.bytes == [0xC3])
    var expectedPRAM = Data(repeating: 0x5A, count: 256)
    expectedPRAM[0] = 0xC3
    #expect(UserDefaults.standard.data(forKey: pramKey) == expectedPRAM)
}
