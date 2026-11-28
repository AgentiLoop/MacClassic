import AVFoundation
import MacClassicCore

@MainActor
final class ClassicAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format: AVAudioFormat
    /// Optional pitch-preserving rate change, for machines whose emulated time does not
    /// keep up with (or runs ahead of) real time.
    private let stretch: AVAudioUnitTimePitch?
    private var queued = 0
    private var generation = 0

    init(sampleRate: Double = MacintoshClassic.audioSampleRate, channels: AVAudioChannelCount = 1,
         timeStretch: Bool = false) {
        format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
        stretch = timeStretch ? AVAudioUnitTimePitch() : nil
    }

    /// Source buffers waiting for the time stretcher, or pending playback without it.
    var queuedBuffers: Int { queued }

    /// Playback speed relative to the generated audio, pitch preserved (timeStretch only).
    func setRate(_ rate: Float) { stretch?.rate = rate }

    func start() throws {
        engine.attach(player)
        if let stretch {
            engine.attach(stretch)
            engine.connect(player, to: stretch, format: format)
            engine.connect(stretch, to: engine.mainMixerNode, format: format)
        } else {
            engine.connect(player, to: engine.mainMixerNode, format: format)
        }
        engine.prepare()
        try engine.start()
    }

    func enqueue(_ samples: [Float]) {
        guard engine.isRunning, !samples.isEmpty, queued < (stretch == nil ? 8 : 32) else { return }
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
        generation += 1
        player.stop()
        engine.stop()
        queued = 0
    }
}
