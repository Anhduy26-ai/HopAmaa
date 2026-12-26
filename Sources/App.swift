import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

@main
struct HopAmApp: App {
    var body: some Scene {
        WindowGroup {
            ETHChordView()
        }
    }
}

struct ChordCell: Identifiable {
    let id = UUID()
    let bar: Int
    let name: String
}

@MainActor
final class ETHViewModel: ObservableObject {
    @Published var trackTitle: String = "Chưa chọn bài nhạc..."
    @Published var tempo: Int = 124
    @Published var tone: String = "F"
    @Published var mainTab: String = "Hợp âm"
    @Published var chordStyle: String = "Piano"
    @Published var audioMode: String = "Bài gốc"
    @Published var sectionViewMode: String = "Audio"
    @Published var isPlaying: Bool = false
    @Published var progress: Double = 0.0
    @Published var duration: Double = 1.0
    @Published var statusText: String = "Bấm vào tên bài hát để chọn file nhạc (.mp3, .m4a, .wav)"

    @Published var waveformSamples: [CGFloat] = (0..<120).map { i in
        let x = Double(i) * 0.25
        return CGFloat(0.2 + 0.7 * abs(sin(x) * cos(x * 0.37)))
    }
    @Published var melodyPoints: [CGFloat] = (0..<80).map { i in
        let x = Double(i) * 0.22
        return CGFloat(0.25 + 0.5 * abs(sin(x + 0.8) * cos(x * 0.5)))
    }

    @Published var chords: [ChordCell] = {
        let pattern = [
            "Bb", "Dm", "Am", "Bb", "C", "Dm", "Am", "Bb",
            "C", "F", "Am", "Dm", "C", "F", "Am", "Bb",
            "C", "Dm", "Am", "Bb", "F", "Em", "Dm", "Am",
            "Bb", "C", "Dm", "Am", "Bb", "F", "Em", "Dm",
            "C", "C", "Am", "Dm", "Am", "Bb", "Bb", "Dm"
        ]
        return pattern.enumerated().map { ChordCell(bar: $0.offset + 9, name: $0.element) }
    }()

    private var player: AVAudioPlayer?
    private var timer: Timer?

    var activeChordIndex: Int {
        guard !chords.isEmpty else { return 0 }
        return min(chords.count - 1, max(0, Int(progress * Double(chords.count))))
    }

    func importAudio(from pickedURL: URL) {
        statusText = "Đang xử lý: \(pickedURL.lastPathComponent)..."
        let hasAccess = pickedURL.startAccessingSecurityScopedResource()
        defer {
            if hasAccess { pickedURL.stopAccessingSecurityScopedResource() }
        }

        do {
            let fm = FileManager.default
            let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let safeName = pickedURL.lastPathComponent.isEmpty ? "audio_input.mp3" : pickedURL.lastPathComponent
            let dest = docs.appendingPathComponent(safeName)

            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.copyItem(at: pickedURL, to: dest)

            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)

            player?.stop()
            let newPlayer = try AVAudioPlayer(contentsOf: dest)
            newPlayer.prepareToPlay()

            self.player = newPlayer
            self.duration = max(0.1, newPlayer.duration)
            self.progress = 0.0
            self.isPlaying = false
            self.trackTitle = dest.deletingPathExtension().lastPathComponent
            self.statusText = "Đã nạp: \(dest.lastPathComponent) (\(Int(newPlayer.duration))s)"
            extractWaveform(from: dest)
        } catch {
            self.statusText = "Lỗi nạp file: \(error.localizedDescription)"
        }
    }

    private func extractWaveform(from url: URL) {
        Task.detached(priority: .utility) {
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                guard fileSize > 100, fileSize < 80_000_000 else {
                    await MainActor.run {
                        self.statusText = "Đã nạp nhạc (bỏ qua phân tích sóng do file lớn hoặc không hợp lệ)."
                    }
                    return
                }

                let file = try AVAudioFile(forReading: url)
                let sampleRate = file.fileFormat.sampleRate > 0 ? file.fileFormat.sampleRate : 44100
                guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: sampleRate,
                                             channels: 1,
                                             interleaved: false) else { return }
                let maxFrames = AVAudioFrameCount(min(file.length, Int64(sampleRate) * 45))
                guard maxFrames > 0,
                      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maxFrames) else { return }

                try file.read(into: buffer, frameCount: maxFrames)
                guard let channelData = buffer.floatChannelData?[0] else { return }
                let count = Int(buffer.frameLength)
                guard count > 0 else { return }

                let bins = 120
                let step = max(1, count / bins)
                var samples: [CGFloat] = []
                for b in 0..<bins {
                    let start = b * step
                    let end = min(count, start + step)
                    var peak: Float = 0.05
                    if start < end {
                        for i in start..<end {
                            let val = abs(channelData[i])
                            if val > peak { peak = val }
                        }
                    }
                    samples.append(CGFloat(min(1.0, max(0.08, peak * 1.35))))
                }
                await MainActor.run {
                    self.waveformSamples = samples
                }
            } catch {
                await MainActor.run {
                    self.statusText = "Đã nạp nhạc, nhưng không đọc được dạng sóng: \(error.localizedDescription)"
                }
            }
        }
    }

    func togglePlay() {
        guard let player else {
            statusText = "Chưa có file nhạc được nạp."
            return
        }
        if player.isPlaying {
            player.pause()
            isPlaying = false
            stopTimer()
        } else {
            do {
                try AVAudioSession.sharedInstance().setActive(true)
            } catch {
            }
            if player.play() {
                isPlaying = true
                startTimer()
                statusText = "Đang phát: \(trackTitle)"
            } else {
                statusText = "Không thể phát file âm thanh này."
            }
        }
    }

    func seek(to normalized: Double) {
        guard let player else { return }
        let clamped = min(1.0, max(0.0, normalized))
        player
