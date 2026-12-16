import SwiftUI

/// Compact Apple iOS Dynamic Island / Apple Music style 5-6 bar equalizer.
/// Uses smooth organic multi-harmonic motion tinted with the real album artwork color,
/// avoiding the fake "random 30-bar wall" look.
struct AudioWaveformView: View {
    let isPlaying: Bool
    let barCount: Int
    let maxHeight: CGFloat
    let barWidth: CGFloat
    let spacing: CGFloat
    let accentColor: Color

    init(
        isPlaying: Bool,
        barCount: Int = 6,
        maxHeight: CGFloat = 16,
        barWidth: CGFloat = 2.4,
        spacing: CGFloat = 2.2,
        accentColor: Color = Color(red: 0.22, green: 0.90, blue: 0.50)
    ) {
        self.isPlaying = isPlaying
        self.barCount = barCount
        self.maxHeight = maxHeight
        self.barWidth = barWidth
        self.spacing = spacing
        self.accentColor = accentColor
    }

    var body: some View {
        let totalWidth = CGFloat(barCount) * barWidth + CGFloat(max(0, barCount - 1)) * spacing

        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isPlaying)) { timeline in
            Canvas { context, size in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let midY = size.height / 2

                for i in 0..<barCount {
                    let level = barLevel(index: i, time: t)
                    let h = max(3.0, CGFloat(level) * size.height)
                    let x = CGFloat(i) * (barWidth + spacing)
                    let rect = CGRect(x: x, y: midY - h / 2, width: barWidth, height: h)
                    let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)

                    let color = isPlaying
                        ? accentColor.opacity(0.65 + 0.35 * level)
                        : Color.white.opacity(0.28)
                    context.fill(path, with: .color(color))
                }
            }
            .frame(width: totalWidth, height: maxHeight)
        }
        .frame(width: totalWidth, height: maxHeight)
    }

    private func barLevel(index: Int, time: TimeInterval) -> Double {
        guard isPlaying else {
            let resting: [Double] = [0.28, 0.45, 0.32, 0.52, 0.36, 0.25]
            return resting[index % resting.count]
        }
        // Distinct prime-ratio frequencies per bar (like Apple Music's live glyph)
        let freqs: [Double] = [3.7, 5.1, 4.3, 6.2, 4.9, 3.3]
        let phases: [Double] = [0.0, 1.4, 2.7, 0.8, 3.5, 2.1]
        let f = freqs[index % freqs.count]
        let p = phases[index % phases.count]

        let wave1 = sin(time * f + p) * 0.5 + 0.5
        let wave2 = sin(time * (f * 0.53) + p * 1.7) * 0.5 + 0.5
        let combined = wave1 * 0.65 + wave2 * 0.35
        // Emphasize center bars slightly like Apple's Dynamic Island capsule
        let centerPos = Double(barCount - 1) / 2.0
        let dist = abs(Double(index) - centerPos) / max(1.0, centerPos)
        let envelope = 1.0 - dist * 0.28
        return min(1.0, max(0.18, combined * envelope))
    }
}
