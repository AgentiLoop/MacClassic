import AVFoundation
import MacClassicCore

@MainActor
final class ClassicAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private var queued = 0
    private var generation = 0

    init(sampleRate: Double = MacintoshClassic.audioSampleRate, channels: AVAudioChannelCount = 1) {
        format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
    }

    func start() throws {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
    }

    func enqueue(_ samples: [Float]) {
        guard engine.isRunning, !samples.isEmpty, queued < 8 else { return }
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
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == current else { return }
                self.queued -= 1
            }
        }
        // Three raster frames absorb ordinary host timer jitter before playback starts.
        if !player.isPlaying && queued >= 3 { player.play() }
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
