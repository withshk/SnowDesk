import AVFoundation
import Foundation

/// Pure-Swift procedural sound synthesizer for subtle winter snow foley & snowman chimes.
/// Requires zero external audio asset files and fails gracefully if audio hardware is unavailable.
@MainActor
final class SnowSoundEngine: SnowWorldAudioDelegate {
    private let preferences: SnowPreferences
    private let engine = AVAudioEngine()
    private var players: [AVAudioPlayerNode] = []
    private var nextPlayerIndex = 0
    private var isEngineReady = false

    private let sampleRate: Double = 44100.0
    private var format: AVAudioFormat!

    private var crunchBuffers: [AVAudioPCMBuffer] = []
    private var whooshBuffer: AVAudioPCMBuffer?
    private var poofBuffer: AVAudioPCMBuffer?
    private var chimeBuffer: AVAudioPCMBuffer?
    private var popBuffer: AVAudioPCMBuffer?

    init(preferences: SnowPreferences) {
        self.preferences = preferences
        setupEngine()
    }

    private func setupEngine() {
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            return
        }
        self.format = fmt

        // Small pool of player nodes so simultaneous snow sounds blend smoothly
        for _ in 0..<6 {
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: fmt)
            players.append(player)
        }

        // Pre-synthesize lightweight PCM buffers
        crunchBuffers = (0..<3).map { seed in makeCrunchBuffer(seed: seed) }.compactMap { $0 }
        whooshBuffer = makeWhooshBuffer()
        poofBuffer = makePoofBuffer()
        chimeBuffer = makeChimeBuffer()
        popBuffer = makePopBuffer()

        do {
            engine.prepare()
            try engine.start()
            isEngineReady = true
        } catch {
            isEngineReady = false
        }
    }

    private func ensureRunning() -> Bool {
        guard preferences.soundEnabled && preferences.soundVolume > 0.01 else { return false }
        if !isEngineReady || !engine.isRunning {
            do {
                try engine.start()
                isEngineReady = true
            } catch {
                return false
            }
        }
        return true
    }

    private func play(buffer: AVAudioPCMBuffer?, gain: Float) {
        guard let buffer, ensureRunning(), !players.isEmpty else { return }
        let player = players[nextPlayerIndex % players.count]
        nextPlayerIndex += 1

        let finalVolume = max(0, min(1, Float(preferences.soundVolume) * gain))
        player.volume = finalVolume
        if player.isPlaying {
            player.stop()
        }
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
        player.play()
    }

    // MARK: - SnowWorldAudioDelegate

    func playSnowCrunch(intensity: Float) {
        guard !crunchBuffers.isEmpty else { return }
        let buf = crunchBuffers[Int.random(in: 0..<crunchBuffers.count)]
        play(buffer: buf, gain: 0.25 + intensity * 0.42)
    }

    func playSnowWhoosh(speed: Float) {
        play(buffer: whooshBuffer, gain: 0.28 + speed * 0.45)
    }

    func playSnowPoof(intensity: Float) {
        play(buffer: poofBuffer, gain: 0.35 + intensity * 0.55)
    }

    func playSnowmanChime() {
        play(buffer: chimeBuffer, gain: 0.72)
    }

    func playPop() {
        play(buffer: popBuffer, gain: 0.48)
    }

    // MARK: - Procedural Waveform Synthesis

    private func makeCrunchBuffer(seed: Int) -> AVAudioPCMBuffer? {
        let duration = 0.115
        let count = Int(sampleRate * duration)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
            return nil
        }
        buf.frameLength = AVAudioFrameCount(count)
        guard let ch = buf.floatChannelData?[0] else { return nil }

        // Soft band-limited crisp snow crunch (simple 2-pole resonator feel via low-pass diff)
        var lp1: Float = 0
        var lp2: Float = 0
        var state: UInt32 = UInt32(14293 + seed * 9973)

        for i in 0..<count {
            let t = Float(i) / Float(count)
            // Soft attack, crisp multi-grain snow squeeze envelope
            let env = sin(t * .pi) * (0.65 + 0.35 * sin(t * .pi * Float(5 + seed)))
            state = state &* 1664525 &+ 1013904223
            let white = (Float(state & 0xFFFF) / 32768.0) - 1.0

            // Bandpass between ~900Hz and ~3800Hz for powdery snow crunch
            lp1 += (white - lp1) * 0.36
            lp2 += (lp1 - lp2) * 0.12
            let band = lp1 - lp2
            ch[i] = band * env * 0.55
        }
        return buf
    }

    private func makeWhooshBuffer() -> AVAudioPCMBuffer? {
        let duration = 0.17
        let count = Int(sampleRate * duration)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
            return nil
        }
        buf.frameLength = AVAudioFrameCount(count)
        guard let ch = buf.floatChannelData?[0] else { return nil }

        var lp: Float = 0
        var state: UInt32 = 88213
        for i in 0..<count {
            let t = Float(i) / Float(count)
            let env = pow(sin(t * .pi), 1.4)
            state = state &* 1664525 &+ 1013904223
            let white = (Float(state & 0xFFFF) / 32768.0) - 1.0
            let cutoff: Float = 0.06 + sin(t * .pi) * 0.16
            lp += (white - lp) * cutoff
            ch[i] = lp * env * 0.65
        }
        return buf
    }

    private func makePoofBuffer() -> AVAudioPCMBuffer? {
        let duration = 0.20
        let count = Int(sampleRate * duration)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
            return nil
        }
        buf.frameLength = AVAudioFrameCount(count)
        guard let ch = buf.floatChannelData?[0] else { return nil }

        var lp: Float = 0
        var phase: Float = 0
        var state: UInt32 = 33199

        for i in 0..<count {
            let t = Float(i) / Float(count)
            let noiseEnv = exp(-t * 10.5) * min(1.0, t * 40.0)
            let thudEnv = exp(-t * 16.0)

            // Soft muffled low snow thud
            let freq: Float = 115.0 - t * 65.0
            phase += 2.0 * .pi * freq / Float(sampleRate)
            let thud = sin(phase) * thudEnv * 0.42

            // Fluffy powdery scatter tail
            state = state &* 1664525 &+ 1013904223
            let white = (Float(state & 0xFFFF) / 32768.0) - 1.0
            lp += (white - lp) * 0.24
            let scatter = lp * noiseEnv * 0.62

            ch[i] = max(-0.9, min(0.9, thud + scatter))
        }
        return buf
    }

    private func makeChimeBuffer() -> AVAudioPCMBuffer? {
        let duration = 0.85
        let count = Int(sampleRate * duration)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
            return nil
        }
        buf.frameLength = AVAudioFrameCount(count)
        guard let ch = buf.floatChannelData?[0] else { return nil }

        // Cozy wintry celesta triad arpeggio: C6, E6, G6, C7
        let notes: [(start: Double, freq: Double, amp: Double)] = [
            (0.00, 1046.50, 0.24),
            (0.07, 1318.51, 0.22),
            (0.14, 1567.98, 0.22),
            (0.22, 2093.00, 0.20)
        ]

        for i in 0..<count {
            let sec = Double(i) / sampleRate
            var sample: Double = 0
            for note in notes {
                let dt = sec - note.start
                guard dt >= 0 else { continue }
                let attack = min(1.0, dt / 0.012)
                let decay = exp(-dt * 6.5)
                let env = attack * decay
                let fundamental = sin(2.0 * .pi * note.freq * dt)
                let shimmer = sin(2.0 * .pi * note.freq * 2.0 * dt) * 0.22 * exp(-dt * 12.0)
                sample += (fundamental + shimmer) * env * note.amp
            }
            ch[i] = Float(max(-0.85, min(0.85, sample)))
        }
        return buf
    }

    private func makePopBuffer() -> AVAudioPCMBuffer? {
        let duration = 0.085
        let count = Int(sampleRate * duration)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
            return nil
        }
        buf.frameLength = AVAudioFrameCount(count)
        guard let ch = buf.floatChannelData?[0] else { return nil }

        var phase: Float = 0
        for i in 0..<count {
            let t = Float(i) / Float(count)
            let env = sin(min(1.0, t * 5.0) * .pi * 0.5) * exp(-t * 14.0)
            let freq: Float = 520.0 + t * 340.0
            phase += 2.0 * .pi * freq / Float(sampleRate)
            ch[i] = sin(phase) * env * 0.38
        }
        return buf
    }
}
