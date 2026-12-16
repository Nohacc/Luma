import AppKit
import SwiftUI

/// True 120fps native AppKit `CALayer` + `CADisplayLink` equalizer.
/// - Zero SwiftUI re-renders during playback
/// - Continuous `phase` integrator (`phase += dt * (0.12 + 0.88 * energy)`) -> ZERO phase teleport on Play/Pause!
/// - Smooth `energy` envelope (`0 <-> 1`) -> gently blooms on Play and melts to resting bars on Pause
/// - Automatically pauses `CADisplayLink` when settled in paused state -> 0.0% idle CPU!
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
        NativeWaveformRepresentable(
            isPlaying: isPlaying,
            barCount: barCount,
            maxHeight: maxHeight,
            barWidth: barWidth,
            spacing: spacing,
            accentNSColor: NSColor(accentColor).usingColorSpace(.sRGB) ?? NSColor.systemGreen
        )
        .frame(width: totalWidth, height: maxHeight)
        .allowsHitTesting(false)
    }
}

private struct NativeWaveformRepresentable: NSViewRepresentable {
    let isPlaying: Bool
    let barCount: Int
    let maxHeight: CGFloat
    let barWidth: CGFloat
    let spacing: CGFloat
    let accentNSColor: NSColor

    func makeNSView(context: Context) -> NativeWaveformNSView {
        let view = NativeWaveformNSView(
            barCount: barCount,
            maxHeight: maxHeight,
            barWidth: barWidth,
            spacing: spacing,
            accentColor: accentNSColor,
            initiallyPlaying: isPlaying
        )
        return view
    }

    func updateNSView(_ nsView: NativeWaveformNSView, context: Context) {
        nsView.configure(
            isPlaying: isPlaying,
            accentColor: accentNSColor
        )
    }
}

@MainActor
private final class NativeWaveformNSView: NSView {
    private let barCount: Int
    private let maxHeight: CGFloat
    private let barWidth: CGFloat
    private let spacing: CGFloat

    private var barLayers: [CALayer] = []
    private var accentColor: NSColor
    private var targetPlaying: Bool
    private var energy: Double
    private var phase: Double = 0
    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0

    private let restingLevels: [Double] = [0.24, 0.34, 0.28, 0.38, 0.30, 0.22]
    private let freqs: [Double] = [3.7, 5.1, 4.3, 6.2, 4.9, 3.3]
    private let phaseOffsets: [Double] = [0.0, 1.4, 2.7, 0.8, 3.5, 2.1]

    init(
        barCount: Int,
        maxHeight: CGFloat,
        barWidth: CGFloat,
        spacing: CGFloat,
        accentColor: NSColor,
        initiallyPlaying: Bool
    ) {
        self.barCount = barCount
        self.maxHeight = maxHeight
        self.barWidth = barWidth
        self.spacing = spacing
        self.accentColor = accentColor
        self.targetPlaying = initiallyPlaying
        self.energy = initiallyPlaying ? 1.0 : 0.0
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        for _ in 0..<barCount {
            let bar = CALayer()
            bar.cornerRadius = barWidth / 2
            bar.actions = [
                "bounds": NSNull(),
                "position": NSNull(),
                "backgroundColor": NSNull(),
                "opacity": NSNull()
            ]
            layer?.addSublayer(bar)
            barLayers.append(bar)
        }
        renderBars()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            displayLink?.invalidate()
            displayLink = nil
        } else {
            ensureLinkRunningIfNeeded()
        }
    }

    override func layout() {
        super.layout()
        renderBars()
    }

    func configure(isPlaying: Bool, accentColor: NSColor) {
        let colorChanged = self.accentColor != accentColor
        self.accentColor = accentColor
        if self.targetPlaying != isPlaying {
            self.targetPlaying = isPlaying
            ensureLinkRunningIfNeeded()
        } else if colorChanged {
            renderBars()
        }
    }

    private func ensureLinkRunningIfNeeded() {
        let needsTick = targetPlaying || energy > 0.004
        guard needsTick, window != nil else {
            displayLink?.isPaused = true
            return
        }
        if displayLink == nil {
            let link = self.displayLink(target: self, selector: #selector(step(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        lastTimestamp = 0
        displayLink?.isPaused = false
    }

    @objc private func step(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt: Double
        if lastTimestamp == 0 {
            dt = 1.0 / 60.0
        } else {
            dt = min(1.0 / 24.0, max(1.0 / 240.0, now - lastTimestamp))
        }
        lastTimestamp = now

        let target: Double = targetPlaying ? 1.0 : 0.0
        // Smooth exponential critically-damped energy ramp (bloom ~0.26s, melt ~0.34s)
        let rate: Double = targetPlaying ? 7.2 : 5.4
        energy += (target - energy) * (1.0 - exp(-dt * rate))

        // Continuous phase integration weighted by energy -> ZERO discontinuity on Play/Pause!
        phase += dt * (0.10 + 0.90 * energy)

        if !targetPlaying && energy < 0.004 {
            energy = 0.0
            link.isPaused = true
        } else if targetPlaying && energy > 0.996 {
            energy = 1.0
        }

        renderBars()
    }

    private func renderBars() {
        let hTotal = max(bounds.height, maxHeight)
        let midY = hTotal * 0.5
        let centerPos = Double(max(1, barCount - 1)) / 2.0

        // Smooth color blend between muted white (paused) and glowing album accent (playing)
        let ac = accentColor.usingColorSpace(.sRGB) ?? NSColor.systemGreen
        let e = CGFloat(energy)
        let r = 1.0 + (ac.redComponent - 1.0) * e
        let g = 1.0 + (ac.greenComponent - 1.0) * e
        let b = 1.0 + (ac.blueComponent - 1.0) * e

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0..<barLayers.count {
            let resting = restingLevels[i % restingLevels.count]
            let f = freqs[i % freqs.count]
            let p = phaseOffsets[i % phaseOffsets.count]
            let w1 = sin(phase * f + p) * 0.5 + 0.5
            let w2 = sin(phase * (f * 0.53) + p * 1.7) * 0.5 + 0.5
            let dist = abs(Double(i) - centerPos) / max(1.0, centerPos)
            let env = 1.0 - dist * 0.26
            let active = min(1.0, max(0.18, (w1 * 0.65 + w2 * 0.35) * env))

            let level = resting + (active - resting) * energy
            let barH = max(3.0, CGFloat(level) * hTotal)
            let x = CGFloat(i) * (barWidth + spacing) + barWidth * 0.5

            let layer = barLayers[i]
            layer.bounds = CGRect(x: 0, y: 0, width: barWidth, height: barH)
            layer.position = CGPoint(x: x, y: midY)

            let alpha = 0.28 + (0.64 + 0.36 * active - 0.28) * energy
            layer.backgroundColor = NSColor(red: r, green: g, blue: b, alpha: CGFloat(alpha)).cgColor
        }
        CATransaction.commit()
    }
}
