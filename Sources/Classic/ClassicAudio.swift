import AVFoundation
import MacClassicCore

@MainActor
final class ClassicAudio {
    /// Not private, so that tests can change the device it plays through.
    let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format: AVAudioFormat
    /// Optional pitch-preserving rate change, for machines whose emulated time does not
    /// keep up with (or runs ahead of) real time.
    private let stretch: AVAudioUnitTimePitch?
    private var queued = 0
    private var generation = 0
    private var connected = false
    /// Between `start` and `stop`: the engine should be running, whatever the output does.
    private var wanted = false
    private var observer: (any NSObjectProtocol)?
    /// The earliest uptime for another attempt to start an engine that would not start.
    private var nextAttempt = 0.0
    /// Receives a line for the session log when the output changes.
    var report: (String) -> Void = { _ in }

    init(sampleRate: Double = MacintoshClassic.audioSampleRate, channels: AVAudioChannelCount = 1,
         timeStretch: Bool = false) {
        format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
        stretch = timeStretch ? AVAudioUnitTimePitch() : nil
    }

    /// Source buffers waiting for the time stretcher, or pending playback without it.
    var queuedBuffers: Int { queued }

    /// Playback speed relative to the generated audio, pitch preserved (timeStretch only).
    func setRate(_ rate: Float) { stretch?.rate = rate }

    /// Starts playing. If this throws, `enqueue` goes on trying while there is sound.
    func start() throws {
        wanted = true
        if observer == nil {
            // The engine stops itself when the output device or its format changes
            // (headphones, a display with speakers going to sleep, another device chosen
            // in System Settings) and says so from a thread of its own.
            observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.outputChanged() }
            }
        }
        try run()
    }

    private func run() throws {
        if !connected {
            engine.attach(player)
            if let stretch {
                engine.attach(stretch)
                engine.connect(player, to: stretch, format: format)
                engine.connect(stretch, to: engine.mainMixerNode, format: format)
            } else {
                engine.connect(player, to: engine.mainMixerNode, format: format)
            }
            connected = true
        }
        engine.prepare()
        try engine.start()
    }

    /// Starts an engine that has stopped. What was scheduled went with the old output.
    private func restart() throws {
        generation += 1
        player.stop()
        queued = 0
        try run()
    }

    private func outputChanged() {
        guard wanted, !engine.isRunning else { return }
        do {
            try restart()
            report("Sound output changed; sound restarted.")
        } catch {
            nextAttempt = ProcessInfo.processInfo.systemUptime + 2
            report("Sound output changed and sound could not restart: \(error.localizedDescription)")
        }
    }

    func enqueue(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        if !engine.isRunning {
            // It never started, or stopped without the handler above having restarted it.
            let now = ProcessInfo.processInfo.systemUptime
            guard wanted, now >= nextAttempt else { return }
            nextAttempt = now + 2
            guard (try? restart()) != nil else { return }
            report("Sound restarted.")
        }
        guard queued < (stretch == nil ? 8 : 32) else { return }
        let channels = Int(format.channelCount)
        let frames = samples.count / channels
        guard frames > 0 else { return }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<channels {
            for frame in 0..<frames {
                buffer.floatChannelData![channel][frame] = samples[frame * channels + channel]
            }
        }
        queued += 1
        let current = generation
        // Downstream time stretching can delay playback callbacks long after the source
        // is consumed. Count available input instead so that latency does not drop audio.
        player.scheduleBuffer(buffer, completionCallbackType: stretch == nil ? .dataPlayedBack : .dataConsumed) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == current else { return }
                self.queued -= 1
            }
        }
        // The time stretcher needs more source lookahead than the direct Classic path.
        if !player.isPlaying && queued >= (stretch == nil ? 3 : 8) { player.play() }
    }

    func finish() {
        if queued > 0 && !player.isPlaying { player.play() }
    }

    func stop() {
        wanted = false
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        generation += 1
        player.stop()
        engine.stop()
        queued = 0
    }
}
