import AppKit
import AVFoundation

/// Bundled ringtone (generated tone as a fallback) that loops until the call is answered, declined or
/// dismissed. A watchdog restarts playback if the audio route changes or the
/// player is interrupted.
final class RingtonePlayer {
    private var player: AVAudioPlayer?
    private var watchdog: Timer?
    private var active = false

    var isRinging: Bool { active }

    func start() {
        active = true
        play()
        watchdog?.invalidate()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.active else { return }
            if self.player?.isPlaying != true {
                self.play()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    func stop() {
        active = false
        watchdog?.invalidate()
        watchdog = nil
        player?.stop()
        player = nil
    }

    // MARK: - Playback

    private func play() {
        if let player {
            player.currentTime = 0
            player.play()
            return
        }
        guard let created = Self.bundledPlayer() ?? Self.generatedPlayer() else {
            // Fall back to the system sound so the call is never silent.
            NSSound.beep()
            return
        }
        created.numberOfLoops = -1
        created.volume = 1.0
        created.prepareToPlay()
        created.play()
        player = created
    }

    /// The bundled ringtone (Contents/Resources/Ringtone.mp3).
    private static func bundledPlayer() -> AVAudioPlayer? {
        guard let url = Bundle.main.url(forResource: "Ringtone", withExtension: "mp3") else { return nil }
        return try? AVAudioPlayer(contentsOf: url)
    }

    /// Generated fallback, used when running outside the app bundle.
    private static func generatedPlayer() -> AVAudioPlayer? {
        guard let data = ringtoneWAV() else { return nil }
        return try? AVAudioPlayer(data: data)
    }

    // MARK: - WAV generation

    private static let sampleRate = 44_100

    private static func ringtoneWAV() -> Data? {
        // Two long rings, then a pause. 6 s per loop.
        let segments: [(seconds: Double, tone: Bool)] = [
            (1.6, true), (0.5, false), (1.6, true), (2.3, false)
        ]
        var samples: [Int16] = []
        samples.reserveCapacity(sampleRate * 7)
        var index = 0

        for segment in segments {
            let count = Int(segment.seconds * Double(sampleRate))
            for i in 0..<count {
                guard segment.tone else {
                    samples.append(0)
                    index += 1
                    continue
                }
                let time = Double(index) / Double(sampleRate)
                // Warble between two close tones, like a classic phone bell.
                let sweep = 1.0 + 0.03 * sin(2 * .pi * 8 * time)
                let first = sin(2 * .pi * 440 * sweep * time)
                let second = sin(2 * .pi * 480 * sweep * time)
                var value = (first * 0.55 + second * 0.45) * 0.5
                // Short attack and release so each ring starts cleanly.
                let fade = 0.012 * Double(sampleRate)
                if Double(i) < fade { value *= Double(i) / fade }
                let remaining = Double(count - i)
                if remaining < fade { value *= remaining / fade }
                samples.append(Int16(max(-1, min(1, value)) * 32_767))
                index += 1
            }
        }
        return wavData(samples: samples)
    }

    private static func wavData(samples: [Int16]) -> Data {
        var data = Data()
        let byteRate = sampleRate * 2
        let dataSize = samples.count * 2

        func append(_ text: String) {
            data.append(contentsOf: Array(text.utf8))
        }
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }

        append("RIFF")
        append32(UInt32(36 + dataSize))
        append("WAVE")
        append("fmt ")
        append32(16)
        append16(1)              // PCM
        append16(1)              // mono
        append32(UInt32(sampleRate))
        append32(UInt32(byteRate))
        append16(2)              // block align
        append16(16)             // bits per sample
        append("data")
        append32(UInt32(dataSize))
        for sample in samples {
            append16(UInt16(bitPattern: sample))
        }
        return data
    }
}
