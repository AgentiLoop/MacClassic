import AVFoundation
import CoreAudio
import Testing
@testable import Classic

private final class Meter: @unchecked Sendable {
    private let lock = NSLock()
    private var highest: Float = 0

    func add(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        let loudest = (0..<Int(buffer.frameLength)).reduce(Float(0)) { max($0, abs(data[0][$1])) }
        lock.withLock { highest = max(highest, loudest) }
    }
    var peak: Float { lock.withLock { highest } }
}

/// Made outside the main actor, because the engine calls it on an audio thread.
private func tap(into meter: Meter) -> AVAudioNodeTapBlock {
    { buffer, _ in meter.add(buffer) }
}

/// Plays a 440 Hz tone 80 dB below full scale, which nobody hears, for half a second.
/// Returns the highest sample that the engine's mixer rendered meanwhile: about 0.0001 when
/// the tone played, 0 when the engine rendered nothing. A peak, so that other tests
/// holding up the main actor between two chunks do not change it.
@MainActor private func renderedPeak(_ audio: ClassicAudio) async throws -> Float {
    let meter = Meter()
    audio.engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil, block: tap(into: meter))
    defer { audio.engine.mainMixerNode.removeTap(onBus: 0) }
    var phase: Float = 0
    for _ in 0..<30 {
        audio.enqueue((0..<368).map { _ in
            phase += 2 * .pi * 440 / 22050
            return 0.0001 * sin(phase)
        })
        try await Task.sleep(nanoseconds: 16_000_000)
    }
    return meter.peak
}

/// Needs an output device, as the window's sound does; a host without one skips this.
@MainActor @Test func soundRestartsAfterItsOutputChanges() async throws {
    let audio = ClassicAudio(sampleRate: 22050, channels: 1)
    var reports: [String] = []
    audio.report = { reports.append($0) }
    guard (try? audio.start()) != nil else { return }
    defer { audio.stop() }
    #expect(try await renderedPeak(audio) > 0.00005)

    // What the engine does when its device or the device's format changes: it stops, and
    // posts this from a thread of its own.
    let engine = audio.engine
    engine.stop()
    await Task.detached {
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }.value
    for _ in 0..<100 where !engine.isRunning { try await Task.sleep(nanoseconds: 20_000_000) }
    #expect(engine.isRunning)
    #expect(reports == ["Sound output changed; sound restarted."])
    #expect(try await renderedPeak(audio) > 0.00005)

    // A stop that nobody announced: the next sound starts the engine again.
    engine.stop()
    #expect(try await renderedPeak(audio) > 0.00005)
    #expect(reports.last == "Sound restarted.")

    // Switched off, it stays off.
    audio.stop()
    #expect(try await renderedPeak(audio) == 0)
    #expect(!engine.isRunning && reports.count == 2)
}

/// Opt-in, MACCLASSIC_SOUND_DEVICE_TEST=1: moves this test's own engine, not the system's
/// default output, to every other output device and back. A device with another channel
/// count or sample rate makes the engine stop and say so for real.
@MainActor @Test func soundSurvivesOtherOutputDevices() async throws {
    guard ProcessInfo.processInfo.environment["MACCLASSIC_SOUND_DEVICE_TEST"] != nil else { return }
    let audio = ClassicAudio(sampleRate: 22050, channels: 1)
    var reports: [String] = []
    audio.report = { reports.append($0) }
    try audio.start()
    defer { audio.stop() }
    let home = audio.engine.outputNode.auAudioUnit.deviceID

    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size)
    var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices)
    let others = devices.filter { device in
        var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var streamsSize: UInt32 = 0
        return device != home && AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &streamsSize) == noErr && streamsSize > 0
    }
    for device in others.flatMap({ [$0, home] }) {
        try audio.engine.outputNode.auAudioUnit.setDeviceID(device)
        try await Task.sleep(nanoseconds: 800_000_000)
        let format = audio.engine.outputNode.outputFormat(forBus: 0)
        let peak = try await renderedPeak(audio)
        print("Sound through device \(device), \(format.channelCount) channels at \(format.sampleRate) Hz: peak \(peak)")
        #expect(peak > 0.00005, "no sound through device \(device)")
    }
    print("Sound output changes: \(reports)")
    #expect(!reports.isEmpty, "no output device here differs enough from the default one to stop the engine")
}
