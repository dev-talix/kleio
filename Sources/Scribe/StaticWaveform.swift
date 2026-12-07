import SwiftUI

/// A lightweight waveform that stays useful before peak data has finished loading.
struct StaticWaveformView: View {
    let samples: [Float]
    let progress: Double
    let onScrubChanged: ((Double) -> Void)?
    let onSeek: (Double) -> Void

    @State private var dragProgress: Double?
    @State private var cachedBarsPath = Path()
    @State private var cachedBarsSize: CGSize = .zero
    @State private var cachedBarsSamples: [Float] = []

    init(
        samples: [Float],
        progress: Double,
        onScrubChanged: ((Double) -> Void)? = nil,
        onSeek: @escaping (Double) -> Void
    ) {
        self.samples = samples
        self.progress = progress
        self.onScrubChanged = onScrubChanged
        self.onSeek = onSeek
    }

    var body: some View {
        GeometryReader { geometry in
            Canvas { context, size in
                guard !samples.isEmpty else {
                    let line = Path(CGRect(x: 0, y: size.height / 2 - 0.5, width: size.width, height: 1))
                    context.fill(line, with: .color(Color.secondary.opacity(0.2)))
                    return
                }

                let barsPath = cachedBarsSize == size && cachedBarsSamples == samples
                    ? cachedBarsPath
                    : Self.makeBarsPath(samples: samples, size: size)

                let splitX = size.width * clampedProgress
                if splitX > 0 {
                    var playedContext = context
                    playedContext.clip(to: Path(CGRect(x: 0, y: 0, width: splitX, height: size.height)))
                    playedContext.fill(barsPath, with: .color(.accentColor))
                }
                if splitX < size.width {
                    var unplayedContext = context
                    unplayedContext.clip(to: Path(CGRect(x: splitX, y: 0, width: size.width - splitX, height: size.height)))
                    unplayedContext.fill(barsPath, with: .color(.secondary.opacity(0.35)))
                }
            }
            .onAppear {
                rebuildBarsCache(for: geometry.size)
            }
            .onChange(of: geometry.size) { _, newSize in
                rebuildBarsCache(for: newSize)
            }
            .onChange(of: samples) { _, _ in
                rebuildBarsCache(for: geometry.size)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let target = fraction(for: value.location.x, width: geometry.size.width)
                        dragProgress = target
                        onScrubChanged?(target)
                    }
                    .onEnded { value in
                        let target = fraction(for: value.location.x, width: geometry.size.width)
                        dragProgress = nil
                        onSeek(target)
                    }
            )
        }
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(Int(clampedProgress * 100)) percent")
        .accessibilityAdjustableAction { direction in
            let step = 0.05
            switch direction {
            case .increment: onSeek(min(1, clampedProgress + step))
            case .decrement: onSeek(max(0, clampedProgress - step))
            @unknown default: break
            }
        }
    }

    private var clampedProgress: Double {
        let value = dragProgress ?? progress
        guard value.isFinite else { return 0 }
        return min(1, max(0, value))
    }

    private func fraction(for location: CGFloat, width: CGFloat) -> Double {
        guard width > 0, location.isFinite else { return 0 }
        return min(1, max(0, Double(location / width)))
    }

    private func rebuildBarsCache(for size: CGSize) {
        cachedBarsSize = size
        cachedBarsSamples = samples
        cachedBarsPath = Self.makeBarsPath(samples: samples, size: size)
    }

    private static func makeBarsPath(samples: [Float], size: CGSize) -> Path {
        guard !samples.isEmpty, size.width > 0, size.height > 0 else { return Path() }
        let pitch: CGFloat = 3.5
        let barCount = max(1, Int(size.width / pitch))
        let center = size.height / 2
        let cornerSize = CGSize(width: 1, height: 1)
        var path = Path()
        for index in 0..<barCount {
            let sample = resampledPeak(in: samples, at: index, barCount: barCount)
            let height = max(2, CGFloat(sample) * size.height)
            let rect = CGRect(
                x: CGFloat(index) * pitch,
                y: center - height / 2,
                width: 2,
                height: height
            )
            path.addRoundedRect(in: rect, cornerSize: cornerSize)
        }
        return path
    }

    private static func resampledPeak(in samples: [Float], at index: Int, barCount: Int) -> Float {
        let start = index * samples.count / barCount
        let end = max(start + 1, (index + 1) * samples.count / barCount)
        let raw = samples[start..<min(end, samples.count)].max() ?? 0
        guard raw.isFinite else { return 0 }
        return min(1, max(0, raw))
    }
}

#Preview {
    StaticWaveformView(
        samples: (0..<160).map { index in Float(0.12 + abs(sin(Double(index) * 0.27)) * 0.88) },
        progress: 0.42,
        onSeek: { _ in }
    )
    .frame(width: 520, height: 44)
    .padding()
}
