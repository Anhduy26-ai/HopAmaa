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
            let rawName = pickedURL.lastPathComponent.isEmpty ? "audio_input.mp3" : pickedURL.lastPathComponent
            let dest = docs.appendingPathComponent(rawName)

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
            self.statusText = "Đã nạp: \(dest.lastPathComponent) (\(Int(newPlayer.duration))s) - đang vẽ sóng..."
            extractWaveformWithAssetReader(from: dest, fallbackSeed: Double(newPlayer.duration))
        } catch {
            self.statusText = "Lỗi nạp file: \(error.localizedDescription)"
        }
    }

    private func extractWaveformWithAssetReader(from url: URL, fallbackSeed: Double) {
        Task { @MainActor in
            let asset = AVURLAsset(url: url)
            guard let track = asset.tracks(withMediaType: .audio).first else {
                applyFallbackWaveform(seed: fallbackSeed)
                self.statusText = "Đã nạp nhạc (hiển thị dạng sóng ước lượng)."
                return
            }

            let outputSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
                AVSampleRateKey: 22050,
                AVNumberOfChannelsKey: 1
            ]

            do {
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
                output.alwaysCopiesSampleData = false

                guard reader.canAdd(output) else {
                    applyFallbackWaveform(seed: fallbackSeed)
                    self.statusText = "Đã nạp nhạc (hiển thị dạng sóng ước lượng)."
                    return
                }
                reader.add(output)

                guard reader.startReading() else {
                    applyFallbackWaveform(seed: fallbackSeed)
                    self.statusText = "Đã nạp nhạc (hiển thị dạng sóng ước lượng)."
                    return
                }

                var peaks: [Float] = []
                let maxPeaks = 600
                while reader.status == .reading, peaks.count < maxPeaks {
                    guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
                    guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                        CMSampleBufferInvalidate(sampleBuffer)
                        continue
                    }

                    var length = 0
                    var dataPointer: UnsafeMutablePointer<Int8>?
                    let status = CMBlockBufferGetDataPointer(blockBuffer,
                                                             atOffset: 0,
                                                             lengthAtOffsetOut: nil,
                                                             totalLengthOut: &length,
                                                             dataPointerOut: &dataPointer)
                    if status == kCMBlockBufferNoErr, let ptr = dataPointer, length >= 2 {
                        let sampleCount = length / 2
                        let int16Ptr = UnsafeRawPointer(ptr).bindMemory(to: Int16.self, capacity: sampleCount)
                        var localMax: Int32 = 0
                        let strideStep = max(1, sampleCount / 64)
                        var i = 0
                        while i < sampleCount {
                            let v = abs(Int32(int16Ptr[i]))
                            if v > localMax { localMax = v }
                            i += strideStep
                        }
                        let norm = min(1.0, Float(localMax) / Float(Int16.max) * 1.4)
                        peaks.append(norm)
                    }
                    CMSampleBufferInvalidate(sampleBuffer)
                }

                if peaks.isEmpty {
                    applyFallbackWaveform(seed: fallbackSeed)
                    self.statusText = "Đã nạp nhạc (hiển thị dạng sóng ước lượng)."
                } else {
                    let bins = 120
                    let step = max(1, peaks.count / bins)
                    var bars: [CGFloat] = []
                    for b in 0..<bins {
                        let start = b * step
                        let end = min(peaks.count, start + step)
                        var maxVal: Float = 0.06
                        if start < end {
                            for idx in start..<end where peaks[idx] > maxVal {
                                maxVal = peaks[idx]
                            }
                        }
                        bars.append(CGFloat(min(1.0, max(0.08, maxVal))))
                    }
                    self.waveformSamples = bars
                    self.statusText = "Đã nạp nhạc và vẽ dạng sóng thành công."
                }
            } catch {
                applyFallbackWaveform(seed: fallbackSeed)
                self.statusText = "Đã nạp nhạc (dùng sóng ước lượng do file nén đặc biệt)."
            }
        }
    }

    private func applyFallbackWaveform(seed: Double) {
        let base = max(1.0, seed.truncatingRemainder(dividingBy: 31.0))
        self.waveformSamples = (0..<120).map { i in
            let x = Double(i) * 0.24 + base
            return CGFloat(0.18 + 0.72 * abs(sin(x) * cos(x * 0.41)))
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
            _ = try? AVAudioSession.sharedInstance().setActive(true)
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
        player.currentTime = clamped * player.duration
        progress = clamped
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let p = self.player else { return }
                if p.duration > 0 {
                    self.progress = p.currentTime / p.duration
                }
                if !p.isPlaying {
                    self.isPlaying = false
                    self.stopTimer()
                }
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

struct ETHChordView: View {
    @StateObject private var vm = ETHViewModel()
    @State private var showPicker = false

    private let bgDark = Color(red: 0.07, green: 0.075, blue: 0.09)
    private let cardDark = Color(red: 0.11, green: 0.12, blue: 0.14)
    private let chordBrown = Color(red: 0.22, green: 0.13, blue: 0.09)
    private let accentOrange = Color(red: 0.96, green: 0.56, blue: 0.20)
    private let waveGreen = Color(red: 0.12, green: 0.55, blue: 0.42)

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 8)

    var body: some View {
        ZStack {
            bgDark.ignoresSafeArea()

            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    Text("ETH")
                        .font(.system(size: 20, weight: .black, design: .rounded))
                        .foregroundColor(.white)
                        .overlay(
                            LinearGradient(colors: [.white, accentOrange], startPoint: .leading, endPoint: .trailing)
                                .mask(Text("ETH").font(.system(size: 20, weight: .black, design: .rounded)))
                        )

                    Button {
                        showPicker = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "music.note")
                                .foregroundColor(accentOrange)
                            Text(vm.trackTitle)
                                .font(.caption.bold())
                                .foregroundColor(.white)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(cardDark)
                        .cornerRadius(6)
                    }

                    Spacer()

                    HStack(spacing: 4) {
                        Text("TEMPO")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.gray)
                        Button("-") { vm.tempo = max(40, vm.tempo - 1) }
                            .foregroundColor(.white)
                        Text("\(vm.tempo)")
                            .font(.caption.bold())
                            .foregroundColor(.white)
                        Button("+") { vm.tempo = min(240, vm.tempo + 1) }
                            .foregroundColor(.white)
                    }

                    HStack(spacing: 4) {
                        Text("TONE")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.gray)
                        Text(vm.tone)
                            .font(.caption.bold())
                            .foregroundColor(accentOrange)
                    }

                    Button {
                        vm.togglePlay()
                    } label: {
                        Image(systemName: vm.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 28))
                            .foregroundColor(accentOrange)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 6)

                HStack(spacing: 12) {
                    tabChip("Hợp âm", icon: "music.quarternote.3")
                    tabChip("Melody", icon: "waveform.path.ecg")
                    Spacer()
                    Label("Cài đặt", systemImage: "slider.horizontal.3")
                        .font(.caption2)
                        .foregroundColor(.gray)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(cardDark)
                        .cornerRadius(5)
                }
                .padding(.horizontal, 10)

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        cardDark
                        HStack(alignment: .center, spacing: 2) {
                            ForEach(vm.waveformSamples.indices, id: \.self) { i in
                                let pct = Double(i) / Double(max(1, vm.waveformSamples.count))
                                RoundedRectangle(cornerRadius: 1)
                                    .fill(pct < 0.08 || pct > 0.9 ? waveGreen : accentOrange.opacity(0.75))
                                    .frame(height: max(4, vm.waveformSamples[i] * (geo.size.height - 20)))
                            }
                        }
                        .padding(.horizontal, 6)

                        HStack {
                            Text("Intro")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.green)
                            Spacer().frame(width: 24)
                            Text("Vocal")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(accentOrange)
                            Spacer()
                            Text("Outro")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.green)
                        }
                        .padding(.horizontal, 8)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top, 4)

                        Rectangle()
                            .fill(Color.white)
                            .frame(width: 2)
                            .offset(x: CGFloat(vm.progress) * max(0, geo.size.width - 2))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                vm.seek(to: Double(value.location.x / max(1, geo.size.width)))
                            }
                    )
                }
                .frame(height: 68)
                .padding(.horizontal, 10)

                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        cardDark
                        Path { path in
                            guard !vm.melodyPoints.isEmpty else { return }
                            let stepX = geo.size.width / CGFloat(max(1, vm.melodyPoints.count - 1))
                            for (idx, val) in vm.melodyPoints.enumerated() {
                                let x = CGFloat(idx) * stepX
                                let y = geo.size.height * (1 - val * 0.75) - 6
                                if idx == 0 {
                                    path.move(to: CGPoint(x: x, y: y))
                                } else {
                                    path.addLine(to: CGPoint(x: x, y: y))
                                }
                            }
                        }
                        .stroke(accentOrange.opacity(0.85), lineWidth: 1.5)

                        Text("Vocal Melody")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.gray)
                            .padding(6)

                        Rectangle()
                            .fill(Color.white.opacity(0.8))
                            .frame(width: 1.5)
                            .offset(x: CGFloat(vm.progress) * max(0, geo.size.width - 2))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .frame(height: 52)
                .padding(.horizontal, 10)

                HStack(spacing: 6) {
                    ForEach(["Piano", "Guitar", "Bass tay trái"], id: \.self) { style in
                        Button(style) { vm.chordStyle = style }
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(vm.chordStyle == style ? Color.white.opacity(0.18) : cardDark)
                            .foregroundColor(vm.chordStyle == style ? .white : .gray)
                            .cornerRadius(5)
                    }

                    Divider().frame(height: 16).background(Color.gray.opacity(0.4))

                    ForEach(["Bài gốc", "Vocal", "Instrumental"], id: \.self) { mode in
                        Button(mode) { vm.audioMode = mode }
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(vm.audioMode == mode ? Color.white.opacity(0.18) : cardDark)
                            .foregroundColor(vm.audioMode == mode ? .white : .gray)
                            .cornerRadius(5)
                    }

                    Spacer()

                    Button("Kéo Vocal Melody") {
                        vm.statusText = "Đã chọn chế độ kéo Vocal Melody"
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(cardDark)
                    .foregroundColor(.white)
                    .cornerRadius(5)

                    Button("Kéo hợp âm cả bài") {
                        vm.statusText = "Đã chọn chế độ kéo hợp âm cả bài"
                    }
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(accentOrange)
                    .foregroundColor(.black)
                    .cornerRadius(5)
                }
                .padding(.horizontal, 10)

                HStack {
                    Text("| Vocal  (0:09 - 4:31)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(accentOrange)
                    Spacer()
                    HStack(spacing: 4) {
                        ForEach(["Audio", "Melody", "Hợp âm"], id: \.self) { item in
                            Button(item) {
                                vm.sectionViewMode = item
                                vm.statusText = "Đang xem: \(item) (phần Vocal đã tách)"
                            }
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(vm.sectionViewMode == item ? Color.red.opacity(0.25) : cardDark)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(vm.sectionViewMode == item ? Color.red : Color.clear, lineWidth: 1)
                            )
                            .foregroundColor(.white)
                            .cornerRadius(4)
                        }
                    }
                }
                .padding(.horizontal, 10)

                ScrollView {
                    LazyVGrid(columns: columns, spacing: 6) {
                        ForEach(vm.chords.indices, id: \.self) { idx in
                            let item = vm.chords[idx]
                            let isActive = idx == vm.activeChordIndex
                            ZStack(alignment: .topLeading) {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(isActive ? accentOrange : chordBrown)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(isActive ? Color.white.opacity(0.6) : accentOrange.opacity(0.22), lineWidth: 1)
                                    )
                                Text("\(item.bar)")
                                    .font(.system(size: 8))
                                    .foregroundColor(isActive ? .black.opacity(0.7) : .gray)
                                    .padding(4)
                                Text(item.name)
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(isActive ? .black : .white)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            .frame(height: 44)
                            .onTapGesture {
                                let pct = Double(idx) / Double(max(1, vm.chords.count))
                                vm.seek(to: pct)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                }

                Text(vm.statusText)
                    .font(.system(size: 10))
                    .foregroundColor(.gray)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 4)
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showPicker) {
            AudioPickerSheet { url in
                vm.importAudio(from: url)
            } onCancel: {
                vm.statusText = "Đã hủy chọn file."
            }
        }
    }

    private func tabChip(_ title: String, icon: String) -> some View {
        Button {
            vm.mainTab = title
        } label: {
            Label(title, systemImage: icon)
                .font(.caption.bold())
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(vm.mainTab == title ? cardDark : Color.clear)
                .foregroundColor(vm.mainTab == title ? accentOrange : .gray)
                .cornerRadius(6)
        }
    }
}

struct AudioPickerSheet: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        var types: [UTType] = [.audio, .mp3, .wav, .aiff, .mpeg4Audio]
        if let m4a = UTType(filenameExtension: "m4a") { types.append(m4a) }
        if let caf = UTType(filenameExtension: "caf") { types.append(caf) }
        if let flac = UTType(filenameExtension: "flac") { types.append(flac) }

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first {
                onPick(url)
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}
