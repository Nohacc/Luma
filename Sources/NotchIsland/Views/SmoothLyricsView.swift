import AppKit
import CoreText
import SwiftUI

// MARK: - Pre-Rasterized Retina CoreText Bitmap Layer (Drawn ONCE -> Zero Re-Rasterization Jitter!)

private final class LyricTextBitmapLayer: CALayer {
    private let framesetter: CTFramesetter

    init(framesetter: CTFramesetter, scale: CGFloat) {
        self.framesetter = framesetter
        super.init()
        contentsScale = scale
        isGeometryFlipped = false
        needsDisplayOnBoundsChange = true
        actions = [
            "position": NSNull(),
            "bounds": NSNull(),
            "frame": NSNull(),
            "opacity": NSNull(),
            "transform": NSNull(),
            "contents": NSNull()
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(in ctx: CGContext) {
        guard bounds.width > 4, bounds.height > 4 else { return }
        ctx.saveGState()
        if contentsAreFlipped() {
            ctx.translateBy(x: 0, y: bounds.height)
            ctx.scaleBy(x: 1.0, y: -1.0)
        }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)
        ctx.textMatrix = .identity

        let path = CGPath(rect: bounds, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }
}

// MARK: - Per-Row Word-by-Word Apple Music Sing Container Layer (Pure 120fps GPU Gradient Mask!)

private struct VisualLineWordSpan {
    let x0: CGFloat
    let x1: CGFloat
    let startTime: Double
    let endTime: Double
}

private final class LyricRowLayer: CALayer {
    let lyricLine: LyricLine
    private let fontSize: CGFloat
    private let framesetter: CTFramesetter
    private let baseTextLayer: LyricTextBitmapLayer
    private let litTextLayer: LyricTextBitmapLayer
    private let maskContainerLayer = CALayer()

    private var stripLayers: [CAGradientLayer] = []
    private var spansByVisualLine: [[VisualLineWordSpan]] = []
    private var hasWordSpans: Bool = false
    private var lastAppliedLitWidth: CGFloat = 0

    var curBaseOpacity: Float = 0.50
    var targetBaseOpacity: Float = 0.50
    var curLitOpacity: Float = 0.0
    var targetLitOpacity: Float = 0.0

    init(line: LyricLine, font: NSFont, fontSize: CGFloat, scale: CGFloat) {
        self.lyricLine = line
        self.fontSize = fontSize

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineHeightMultiple = 1.14

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph
        ]
        let attrStr = NSAttributedString(string: line.text, attributes: attrs)
        let fs = CTFramesetterCreateWithAttributedString(attrStr as CFAttributedString)
        self.framesetter = fs
        self.baseTextLayer = LyricTextBitmapLayer(framesetter: fs, scale: scale)
        self.litTextLayer = LyricTextBitmapLayer(framesetter: fs, scale: scale)
        super.init()

        contentsScale = scale
        actions = [
            "position": NSNull(),
            "bounds": NSNull(),
            "frame": NSNull(),
            "opacity": NSNull(),
            "transform": NSNull()
        ]
        maskContainerLayer.actions = actions

        baseTextLayer.opacity = curBaseOpacity
        litTextLayer.opacity = 0.0
        litTextLayer.mask = maskContainerLayer

        addSublayer(baseTextLayer)
        addSublayer(litTextLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var supportsWordSweep: Bool { hasWordSpans }

    func updateScale(_ scale: CGFloat) {
        contentsScale = scale
        baseTextLayer.contentsScale = scale
        litTextLayer.contentsScale = scale
        baseTextLayer.setNeedsDisplay()
        litTextLayer.setNeedsDisplay()
    }

    func measureHeight(forWidth width: CGFloat) -> CGFloat {
        guard width > 10 else { return 20 }
        let constraint = CGSize(width: width, height: .greatestFiniteMagnitude)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: 0),
            nil,
            constraint,
            nil
        )
        return ceil(suggested.height) + 4
    }

    /// Computes exact CoreText visual-line bands and per-word horizontal `[x0, x1]` coordinates ONCE per layout!
    func layoutTextAndWordMasks(for rect: CGRect) {
        self.frame = rect
        let localBounds = CGRect(origin: .zero, size: rect.size)
        baseTextLayer.frame = localBounds
        litTextLayer.frame = localBounds
        maskContainerLayer.frame = localBounds
        baseTextLayer.setNeedsDisplay()
        litTextLayer.setNeedsDisplay()

        // Rebuild per-visual-line gradient mask strips
        for s in stripLayers { s.removeFromSuperlayer() }
        stripLayers.removeAll(keepingCapacity: true)
        spansByVisualLine.removeAll(keepingCapacity: true)
        hasWordSpans = false
        lastAppliedLitWidth = rect.width

        guard !lyricLine.words.isEmpty, rect.width > 12, rect.height > 8 else { return }

        let ctPath = CGPath(rect: localBounds, transform: nil)
        let ctFrame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), ctPath, nil)
        guard let cfLines = CTFrameGetLines(ctFrame) as? [CTLine], !cfLines.isEmpty else { return }

        var origins = [CGPoint](repeating: .zero, count: cfLines.count)
        CTFrameGetLineOrigins(ctFrame, CFRange(location: 0, length: 0), &origins)

        // Compute top-down vertical bands partitioned at midpoints between lines
        // so Vietnamese double diacritics (ệ, ộ, ứ...) are NEVER clipped!
        var rawTops: [CGFloat] = []
        var rawBottoms: [CGFloat] = []
        rawTops.reserveCapacity(cfLines.count)
        rawBottoms.reserveCapacity(cfLines.count)

        for i in cfLines.indices {
            var asc: CGFloat = 0
            var desc: CGFloat = 0
            var lead: CGFloat = 0
            CTLineGetTypographicBounds(cfLines[i], &asc, &desc, &lead)
            let topDownTop = rect.height - (origins[i].y + asc)
            let topDownBottom = rect.height - (origins[i].y - desc)
            rawTops.append(topDownTop)
            rawBottoms.append(topDownBottom)
        }

        let noAnim: [String: CAAction] = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "locations": NSNull(),
            "opacity": NSNull(),
            "colors": NSNull()
        ]

        for i in cfLines.indices {
            let ctLine = cfLines[i]
            let origin = origins[i]
            let lineRange = CTLineGetStringRange(ctLine)
            let lineStart = lineRange.location
            let lineEnd = lineRange.location + lineRange.length

            let bandTop: CGFloat = (i == 0) ? 0 : (rawBottoms[i - 1] + rawTops[i]) * 0.5
            let bandBottom: CGFloat = (i == cfLines.count - 1) ? rect.height : (rawBottoms[i] + rawTops[i + 1]) * 0.5
            let bandH = max(1, bandBottom - bandTop)

            let strip = CAGradientLayer()
            strip.actions = noAnim
            strip.frame = CGRect(x: 0, y: bandTop, width: rect.width, height: bandH)
            strip.colors = [NSColor.black.cgColor, NSColor.clear.cgColor]
            strip.startPoint = CGPoint(x: 0.0, y: 0.5)
            strip.endPoint = CGPoint(x: 1.0, y: 0.5)
            strip.locations = [0.0, 0.0]
            strip.opacity = 0.0
            maskContainerLayer.addSublayer(strip)
            stripLayers.append(strip)

            var lineSpans: [VisualLineWordSpan] = []
            for w in lyricLine.words {
                let wStart = w.rangeLocation
                let wEnd = w.rangeLocation + w.rangeLength
                let overlapStart = max(lineStart, wStart)
                let overlapEnd = min(lineEnd, wEnd)
                guard overlapEnd > overlapStart else { continue }

                let x0 = origin.x + CTLineGetOffsetForStringIndex(ctLine, overlapStart, nil)
                let x1 = origin.x + CTLineGetOffsetForStringIndex(ctLine, overlapEnd, nil)
                guard x1 > x0 else { continue }

                // If a single word wraps across two lines, proportionally split its time slice
                let totalLen = max(1, w.rangeLength)
                let frac0 = Double(overlapStart - wStart) / Double(totalLen)
                let frac1 = Double(overlapEnd - wStart) / Double(totalLen)
                let dur = max(0.05, w.endTime - w.startTime)
                let t0 = w.startTime + dur * frac0
                let t1 = w.startTime + dur * frac1

                lineSpans.append(VisualLineWordSpan(x0: x0, x1: x1, startTime: t0, endTime: t1))
            }

            if !lineSpans.isEmpty {
                hasWordSpans = true
            }
            spansByVisualLine.append(lineSpans)
        }
    }

    /// Updates ONLY GPU `CAGradientLayer.locations` at 120fps for silky Apple Music Sing word-by-word glow!
    func applyWordSweep(at songTime: Double) {
        guard hasWordSpans, lastAppliedLitWidth > 4 else { return }
        let w = lastAppliedLitWidth
        let feather = max(10.0, min(22.0, fontSize * 0.90))

        for lineIdx in stripLayers.indices {
            let strip = stripLayers[lineIdx]
            let spans = spansByVisualLine[lineIdx]
            guard !spans.isEmpty else {
                strip.opacity = 0.0
                continue
            }

            let firstStart = spans.first!.startTime
            let lastEnd = spans.last!.endTime

            if songTime <= firstStart {
                strip.opacity = 0.0
                continue
            }

            if songTime >= lastEnd {
                strip.opacity = 1.0
                strip.locations = [1.0, 1.0]
                continue
            }

            // Compute smooth horizontal wavefront `litX` across the words on this visual line
            var litX: CGFloat = spans.first!.x0
            for span in spans {
                if songTime >= span.endTime {
                    litX = max(litX, span.x1)
                } else if songTime >= span.startTime {
                    let rawU = max(0.0, min(1.0, (songTime - span.startTime) / max(0.04, span.endTime - span.startTime)))
                    // Organic Apple Music Sing pacing curve (linear + gentle smoothstep)
                    let smoothU = rawU * 0.78 + (rawU * rawU * (3.0 - 2.0 * rawU)) * 0.22
                    let wordX = span.x0 + (span.x1 - span.x0) * CGFloat(smoothU)
                    litX = max(litX, wordX)
                    break
                } else {
                    break
                }
            }

            // Align solid-white boundary directly at `litX` with a compact soft leading feather
            // so words light up right as the vocal hits (never jumping ahead of the singer!).
            let p0 = max(0.0, min(1.0, Double(litX / w)))
            let p1 = max(p0, min(1.0, Double((litX + feather * 0.65) / w)))
            strip.opacity = 1.0
            strip.locations = [NSNumber(value: p0), NSNumber(value: p1)]
        }
    }

    func setAllStripsFullLit() {
        for strip in stripLayers {
            strip.opacity = 1.0
            strip.locations = [1.0, 1.0]
        }
    }

    func applyOpacities() {
        baseTextLayer.opacity = curBaseOpacity
        litTextLayer.opacity = curLitOpacity
    }
}

// MARK: - 100% Native 120fps CADisplayLink + CALayer Word-by-Word Lyrics View

struct SmoothLyricsView: NSViewRepresentable {
    var media: MediaMonitor
    var lyrics: LyricsService
    let lines: [LyricLine]
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let horizontalPadding: CGFloat
    let isActive: Bool
    var syncOffset: Double = 0
    let onSeekToSeconds: (Double) -> Void

    func makeNSView(context: Context) -> NativeLyricsNSView {
        let view = NativeLyricsNSView()
        view.configure(
            media: media,
            lyrics: lyrics,
            lines: lines,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            horizontalPadding: horizontalPadding,
            isActive: isActive,
            onSeekToSeconds: onSeekToSeconds
        )
        return view
    }

    func updateNSView(_ nsView: NativeLyricsNSView, context: Context) {
        nsView.configure(
            media: media,
            lyrics: lyrics,
            lines: lines,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            horizontalPadding: horizontalPadding,
            isActive: isActive,
            onSeekToSeconds: onSeekToSeconds
        )
    }
}

@MainActor
final class NativeLyricsNSView: NSView {
    private let viewportLayer = CALayer()
    private let contentLayer = CALayer()
    private let fadeMaskLayer = CAGradientLayer()

    private weak var media: MediaMonitor?
    private weak var lyrics: LyricsService?
    private var lines: [LyricLine] = []
    private var fontSize: CGFloat = 14
    private var lineSpacing: CGFloat = 10
    private var horizontalPadding: CGFloat = 4
    private var isActive: Bool = true
    private var onSeekToSeconds: ((Double) -> Void)?

    private var rowLayers: [LyricRowLayer] = []
    private var rowMidYs: [CGFloat] = []
    private var rowFrames: [CGRect] = []
    private var totalContentHeight: CGFloat = 0
    private var lastLayoutWidth: CGFloat = 0

    // Active line & 120fps spring scroll physics
    private var activeIdx: Int? = nil
    private var hasInitializedScroll: Bool = false
    private var curScrollY: CGFloat = 0
    private var velScrollY: CGFloat = 0
    private var targetScrollY: CGFloat = 0
    private var userScrollOffset: CGFloat = 0
    private var targetUserScrollOffset: CGFloat = 0
    private var recenterWorkItem: DispatchWorkItem?

    private var displayLink: CADisplayLink?
    private var lastFrameTime: CFTimeInterval = 0
    private var idleWatchTimer: Timer?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true

        // Note: `NativeLyricsNSView.isFlipped == true` already flips `self.layer` once (top-down).
        viewportLayer.masksToBounds = true
        viewportLayer.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
        layer?.addSublayer(viewportLayer)

        contentLayer.anchorPoint = CGPoint(x: 0, y: 0)
        contentLayer.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
        viewportLayer.addSublayer(contentLayer)

        // Smooth Apple Music / Spotify top & bottom feather mask
        fadeMaskLayer.colors = [
            NSColor.clear.cgColor,
            NSColor.black.cgColor,
            NSColor.black.cgColor,
            NSColor.clear.cgColor
        ]
        fadeMaskLayer.locations = [0.0, 0.13, 0.87, 1.0]
        fadeMaskLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        fadeMaskLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        fadeMaskLayer.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
        viewportLayer.mask = fadeMaskLayer
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopLoops()
        } else {
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            for r in rowLayers where r.contentsScale != scale {
                r.updateScale(scale)
            }
            updateIdleWatchTimer()
            ensureDisplayLinkRunning()
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        viewportLayer.frame = bounds
        fadeMaskLayer.frame = bounds
        CATransaction.commit()

        if abs(bounds.width - lastLayoutWidth) > 0.5, bounds.width > 16 {
            rebuildRowFrames()
            refreshActiveLineAndSweep(snapScrollImmediately: !hasInitializedScroll)
        } else if bounds.height > 10 {
            updateTargets(snapImmediately: !hasInitializedScroll)
        }
    }

    func configure(
        media: MediaMonitor,
        lyrics: LyricsService,
        lines: [LyricLine],
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        horizontalPadding: CGFloat,
        isActive: Bool,
        onSeekToSeconds: @escaping (Double) -> Void
    ) {
        self.media = media
        self.lyrics = lyrics
        self.onSeekToSeconds = onSeekToSeconds

        let contentChanged =
            self.lines.count != lines.count ||
            self.lines.first?.text != lines.first?.text ||
            self.lines.last?.text != lines.last?.text ||
            self.lines.first?.hasExactWordTiming != lines.first?.hasExactWordTiming ||
            self.fontSize != fontSize ||
            self.lineSpacing != lineSpacing ||
            self.horizontalPadding != horizontalPadding

        let activeChanged = (self.isActive != isActive)
        self.isActive = isActive

        if contentChanged {
            self.lines = lines
            self.fontSize = fontSize
            self.lineSpacing = lineSpacing
            self.horizontalPadding = horizontalPadding
            self.userScrollOffset = 0
            self.targetUserScrollOffset = 0
            self.recenterWorkItem?.cancel()
            self.hasInitializedScroll = false
            rebuildRowLayers()
            rebuildRowFrames()
        }

        refreshActiveLineAndSweep(snapScrollImmediately: !hasInitializedScroll)

        if activeChanged {
            updateIdleWatchTimer()
            if !isActive {
                displayLink?.isPaused = true
            } else {
                ensureDisplayLinkRunning()
            }
        } else {
            updateIdleWatchTimer()
            if isActive && (media.state.isPlaying || media.liveScrubFraction != nil) {
                ensureDisplayLinkRunning()
            }
        }
    }

    // MARK: - Native Mouse & Trackpad Interaction

    override func scrollWheel(with event: NSEvent) {
        guard isActive, !lines.isEmpty else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 14.0
        let maxScroll = max(160, totalContentHeight)
        targetUserScrollOffset = max(-maxScroll, min(maxScroll, targetUserScrollOffset + delta))
        ensureDisplayLinkRunning()

        recenterWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.targetUserScrollOffset = 0
            self.ensureDisplayLinkRunning()
        }
        recenterWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: item)
    }

    override func mouseDown(with event: NSEvent) {
        guard isActive, !lines.isEmpty else { return }
        let localPt = convert(event.locationInWindow, from: nil)
        let contentY = localPt.y - curScrollY
        for (idx, frame) in rowFrames.enumerated() {
            let expanded = frame.insetBy(dx: -8, dy: -(lineSpacing * 0.45))
            if expanded.contains(CGPoint(x: localPt.x, y: contentY)) {
                if let t = lines[idx].time {
                    recenterWorkItem?.cancel()
                    targetUserScrollOffset = 0
                    userScrollOffset = 0
                    activeIdx = idx
                    updateTargets(snapImmediately: false)
                    let adjustedSec = max(0, t - (lyrics?.currentTrackOffset ?? 0))
                    onSeekToSeconds?(adjustedSec)
                }
                return
            }
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isActive && !lines.isEmpty {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    // MARK: - Layer Construction & Layout (Runs ONCE per song/resize)

    private func rebuildRowLayers() {
        for layer in rowLayers {
            layer.removeFromSuperlayer()
        }
        rowLayers.removeAll(keepingCapacity: true)

        let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0

        for line in lines {
            let row = LyricRowLayer(line: line, font: font, fontSize: fontSize, scale: scale)
            contentLayer.addSublayer(row)
            rowLayers.append(row)
        }
    }

    private func rebuildRowFrames() {
        let width = bounds.width
        guard width > 16 else { return }
        lastLayoutWidth = width

        let textWidth = max(20, width - horizontalPadding * 2)
        rowFrames.removeAll(keepingCapacity: true)
        rowMidYs.removeAll(keepingCapacity: true)

        var y: CGFloat = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for row in rowLayers {
            let h = row.measureHeight(forWidth: textWidth)
            let frame = CGRect(x: horizontalPadding, y: y, width: textWidth, height: h)
            row.layoutTextAndWordMasks(for: frame)
            rowFrames.append(frame)
            rowMidYs.append(frame.midY)
            y += h + lineSpacing
        }
        totalContentHeight = max(0, y - lineSpacing)
        contentLayer.bounds = CGRect(x: 0, y: 0, width: width, height: max(bounds.height, totalContentHeight))
        CATransaction.commit()
    }

    // MARK: - Live Position & Word-by-Word Sweep

    /// Light 0.12s watcher ONLY to wake up `CADisplayLink` when user begins dragging the scrubber while paused
    /// or resumes playback externally — costs ~0.00% CPU when paused!
    private func updateIdleWatchTimer() {
        let shouldWatch = isActive && window != nil && !lines.isEmpty
        if shouldWatch {
            if idleWatchTimer == nil {
                idleWatchTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, let media = self.media else { return }
                        if media.state.isPlaying || media.liveScrubFraction != nil {
                            if self.displayLink?.isPaused != false {
                                self.ensureDisplayLinkRunning()
                            }
                        } else {
                            self.refreshActiveLineAndSweep(snapScrollImmediately: false)
                        }
                    }
                }
            }
        } else {
            idleWatchTimer?.invalidate()
            idleWatchTimer = nil
        }
    }

    private func currentSongPosition() -> Double {
        guard let media else { return 0 }
        if let scrubFrac = media.liveScrubFraction, media.state.duration > 0 {
            return scrubFrac * media.state.duration
        }
        return media.state.interpolatedPosition(at: Date())
    }

    private func refreshActiveLineAndSweep(snapScrollImmediately: Bool) {
        guard let media, let lyrics, !lines.isEmpty else { return }
        let pos = currentSongPosition()
        let nextIdx = lyrics.activeLineIndex(at: pos, duration: media.state.duration)
        if nextIdx != activeIdx || snapScrollImmediately || !hasInitializedScroll {
            activeIdx = nextIdx
            updateTargets(snapImmediately: snapScrollImmediately)
        }
        // Apply live 120fps word-by-word sweep on the active row (and smoothly finish previous row!)
        let syncedTime = pos + LyricsService.syncLeadSeconds + lyrics.currentTrackOffset
        if let aIdx = activeIdx, rowLayers.indices.contains(aIdx) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            rowLayers[aIdx].applyWordSweep(at: syncedTime)
            if aIdx > 0 {
                rowLayers[aIdx - 1].setAllStripsFullLit()
            }
            CATransaction.commit()
        }
    }

    private func updateTargets(snapImmediately: Bool) {
        guard bounds.height > 10, !rowMidYs.isEmpty else { return }

        // Spotify-style intro & playback positioning:
        // - Intro (`activeIdx == nil`): Line 0 rests cleanly in vertical middle (52%), softly dimmed
        // - Active singing: active line glides smoothly to 42% optical center!
        let focusIdx = min(rowMidYs.count - 1, max(0, activeIdx ?? 0))
        let focusY = rowMidYs[focusIdx]
        let anchorRatio: CGFloat = (activeIdx == nil) ? 0.52 : 0.42
        targetScrollY = (bounds.height * anchorRatio) - focusY

        for idx in rowLayers.indices {
            let row = rowLayers[idx]
            let isRowActive = (activeIdx == idx)
            if isRowActive && row.supportsWordSweep {
                // Active word-by-word row: unsung words rest at readable 0.36 dim white,
                // while `litTextLayer` sweeps pure crisp 1.0 white word-by-word on top!
                row.targetBaseOpacity = 0.36
                row.targetLitOpacity = 1.0
            } else {
                row.targetBaseOpacity = desiredInactiveOpacity(for: idx, activeIdx: activeIdx)
                row.targetLitOpacity = 0.0
            }
        }

        if snapImmediately {
            hasInitializedScroll = true
            curScrollY = targetScrollY + userScrollOffset
            velScrollY = 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contentLayer.position = CGPoint(x: 0, y: curScrollY)
            for row in rowLayers {
                row.curBaseOpacity = row.targetBaseOpacity
                row.curLitOpacity = row.targetLitOpacity
                row.applyOpacities()
            }
            CATransaction.commit()
        } else {
            hasInitializedScroll = true
            ensureDisplayLinkRunning()
        }
    }

    private func desiredInactiveOpacity(for idx: Int, activeIdx: Int?) -> Float {
        guard let active = activeIdx else {
            if idx == 0 { return 0.58 }
            if idx == 1 { return 0.46 }
            if idx == 2 { return 0.36 }
            return 0.26
        }
        if idx == active { return 1.0 } // Plain unsynced fallback
        let dist = abs(idx - active)
        if idx < active {
            if dist == 1 { return 0.32 }
            if dist == 2 { return 0.22 }
            return 0.14
        } else {
            if dist == 1 { return 0.56 }
            if dist == 2 { return 0.44 }
            if dist == 3 { return 0.34 }
            return 0.22
        }
    }

    // MARK: - 120fps CADisplayLink Critically-Damped Spring + Word Sweep Engine

    private func ensureDisplayLinkRunning() {
        guard isActive, window != nil, !rowLayers.isEmpty else {
            displayLink?.isPaused = true
            return
        }
        let wasPaused = (displayLink == nil || displayLink?.isPaused == true)
        if displayLink == nil {
            let link = self.displayLink(target: self, selector: #selector(stepFrame(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        if wasPaused {
            lastFrameTime = 0
            displayLink?.isPaused = false
        }
    }

    private func stopLoops() {
        displayLink?.invalidate()
        displayLink = nil
        idleWatchTimer?.invalidate()
        idleWatchTimer = nil
        recenterWorkItem?.cancel()
        recenterWorkItem = nil
    }

    @objc private func stepFrame(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt: CGFloat
        if lastFrameTime == 0 {
            dt = 1.0 / 60.0
        } else {
            dt = CGFloat(min(1.0 / 30.0, max(1.0 / 240.0, now - lastFrameTime)))
        }
        lastFrameTime = now

        // 1. Live active line check + 120fps per-word sweep
        let pos = currentSongPosition()
        if let media, let lyrics, !lines.isEmpty {
            let nextIdx = lyrics.activeLineIndex(at: pos, duration: media.state.duration)
            if nextIdx != activeIdx {
                activeIdx = nextIdx
                updateTargets(snapImmediately: false)
            }
        }

        // 2. Smooth manual trackpad scroll + critically-damped harmonic spring
        userScrollOffset += (targetUserScrollOffset - userScrollOffset) * (1.0 - exp(-dt * 18.0))
        let desiredY = targetScrollY + userScrollOffset

        let stiffness: CGFloat = 200.0
        let damping: CGFloat = 28.0
        let subDt = dt * 0.5
        for _ in 0..<2 {
            let accel = -stiffness * (curScrollY - desiredY) - damping * velScrollY
            velScrollY += accel * subDt
            curScrollY += velScrollY * subDt
        }

        // 3. Smooth GPU opacity interpolation + active word-by-word mask update in ONE VSync transaction!
        let opFactor = Float(1.0 - exp(-dt * 11.5))
        var maxOpDelta: Float = 0
        let syncedTime = pos + LyricsService.syncLeadSeconds + (lyrics?.currentTrackOffset ?? 0)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.position = CGPoint(x: 0, y: curScrollY)

        for idx in rowLayers.indices {
            let row = rowLayers[idx]
            var changed = false

            let baseDiff = row.targetBaseOpacity - row.curBaseOpacity
            if abs(baseDiff) > 0.002 {
                row.curBaseOpacity += baseDiff * opFactor
                maxOpDelta = max(maxOpDelta, abs(row.targetBaseOpacity - row.curBaseOpacity))
                changed = true
            } else if row.curBaseOpacity != row.targetBaseOpacity {
                row.curBaseOpacity = row.targetBaseOpacity
                changed = true
            }

            let litDiff = row.targetLitOpacity - row.curLitOpacity
            if abs(litDiff) > 0.002 {
                row.curLitOpacity += litDiff * opFactor
                maxOpDelta = max(maxOpDelta, abs(row.targetLitOpacity - row.curLitOpacity))
                changed = true
            } else if row.curLitOpacity != row.targetLitOpacity {
                row.curLitOpacity = row.targetLitOpacity
                changed = true
            }

            if changed {
                row.applyOpacities()
            }

            if idx == activeIdx {
                row.applyWordSweep(at: syncedTime)
            } else if idx == (activeIdx ?? -1) - 1 && row.curLitOpacity > 0.01 {
                row.setAllStripsFullLit()
            }
        }
        CATransaction.commit()

        let scrollSettled =
            abs(curScrollY - desiredY) < 0.12 &&
            abs(velScrollY) < 0.25 &&
            abs(userScrollOffset - targetUserScrollOffset) < 0.12

        let isActivelyMoving = (media?.state.isPlaying == true) || (media?.liveScrubFraction != nil)
        if !isActivelyMoving && scrollSettled && maxOpDelta < 0.003 {
            curScrollY = desiredY
            velScrollY = 0
            userScrollOffset = targetUserScrollOffset
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contentLayer.position = CGPoint(x: 0, y: curScrollY)
            CATransaction.commit()
            link.isPaused = true
        }
    }
}

// MARK: - YouTube-Smooth 120fps Sub-Pixel CADisplayLink Progress Scrubber (Zero SwiftUI Re-Renders!)

/// 100% Native AppKit `CALayer` + `CADisplayLink` continuous sub-pixel progress bar:
/// - ZERO SwiftUI state mutations during drag (writes directly to `@ObservationIgnored media.liveScrubFraction`)
/// - YouTube-style translucent ghost preview bar following hover cursor
/// - Silky 120fps track & thumb expansion on hover/drag
/// - Drives live word-by-word lyrics scrub directly with zero stutter!
struct LiveProgressScrubberView: View {
    var media: MediaMonitor
    let fillColor: Color
    let idleTrackOpacity: Double
    let timestampOpacity: Double
    let barHeightIdle: CGFloat
    let barHeightActive: CGFloat
    var isActive: Bool = true

    var body: some View {
        NativeProgressScrubberRepresentable(
            media: media,
            fillNSColor: NSColor(fillColor).usingColorSpace(.sRGB) ?? NSColor.white,
            idleTrackOpacity: idleTrackOpacity,
            timestampOpacity: timestampOpacity,
            barHeightIdle: barHeightIdle,
            barHeightActive: barHeightActive,
            isActive: isActive,
            isPlaying: media.state.isPlaying,
            duration: media.state.duration,
            position: media.state.position,
            positionAnchorDate: media.state.positionAnchorDate,
            hasActiveTrack: media.state.hasActiveTrack
        )
        .frame(height: 33)
    }
}

private struct NativeProgressScrubberRepresentable: NSViewRepresentable {
    var media: MediaMonitor
    let fillNSColor: NSColor
    let idleTrackOpacity: Double
    let timestampOpacity: Double
    let barHeightIdle: CGFloat
    let barHeightActive: CGFloat
    let isActive: Bool
    let isPlaying: Bool
    let duration: Double
    let position: Double
    let positionAnchorDate: Date
    let hasActiveTrack: Bool

    func makeNSView(context: Context) -> NativeProgressScrubberNSView {
        let view = NativeProgressScrubberNSView()
        view.configure(
            media: media,
            fillColor: fillNSColor,
            idleTrackOpacity: idleTrackOpacity,
            timestampOpacity: timestampOpacity,
            barHeightIdle: barHeightIdle,
            barHeightActive: barHeightActive,
            isActive: isActive
        )
        return view
    }

    func updateNSView(_ nsView: NativeProgressScrubberNSView, context: Context) {
        nsView.configure(
            media: media,
            fillColor: fillNSColor,
            idleTrackOpacity: idleTrackOpacity,
            timestampOpacity: timestampOpacity,
            barHeightIdle: barHeightIdle,
            barHeightActive: barHeightActive,
            isActive: isActive
        )
    }
}

@MainActor
private final class NativeProgressScrubberNSView: NSView {
    private let trackLayer = CALayer()
    private let hoverFillLayer = CALayer()
    private let fillLayer = CALayer()
    private let thumbLayer = CALayer()
    private let leftTimeLayer = CATextLayer()
    private let rightTimeLayer = CATextLayer()

    private weak var media: MediaMonitor?
    private var fillColor: NSColor = .white
    private var idleTrackOpacity: Double = 0.18
    private var timestampOpacity: Double = 0.55
    private var barHeightIdle: CGFloat = 4.0
    private var barHeightActive: CGFloat = 6.5
    private var isActive: Bool = true

    private var isHovering: Bool = false
    private var hoverFraction: Double = 0
    private var isDragging: Bool = false
    private var dragFraction: Double = 0
    private var hadHardwareButtonAtMouseDown: Bool = false
    private var lastDragEventAt: CFTimeInterval = 0
    private var curVisualFrac: CGFloat = 0
    private var hasInitVisualFrac: Bool = false
    private var isGlidingToTarget: Bool = false
    private var lastTrackIdentity: String = ""
    private var curHoverMix: CGFloat = 0
    private var curDragMix: CGFloat = 0
    private var lastThumbD: CGFloat = -1
    private var lastDisplayedSec: Int = -1
    private var lastDisplayedDur: Int = -1
    private var lastDraggingColorState: Bool? = nil
    private var trackingArea: NSTrackingArea?

    private var displayLink: CADisplayLink?
    private var lastFrameTime: CFTimeInterval = 0
    nonisolated(unsafe) private var globalMouseUpMonitor: Any?
    nonisolated(unsafe) private var localMouseUpMonitor: Any?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        let noAnim: [String: CAAction] = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "cornerRadius": NSNull(),
            "backgroundColor": NSNull(),
            "foregroundColor": NSNull(),
            "opacity": NSNull(),
            "shadowPath": NSNull(),
            "string": NSNull()
        ]
        trackLayer.actions = noAnim
        hoverFillLayer.actions = noAnim
        fillLayer.actions = noAnim
        thumbLayer.actions = noAnim
        leftTimeLayer.actions = noAnim
        rightTimeLayer.actions = noAnim

        // Left-center anchorPoint eliminates origin rounding jitter when updating bar widths at 60/120Hz!
        trackLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
        hoverFillLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
        fillLayer.anchorPoint = CGPoint(x: 0, y: 0.5)

        hoverFillLayer.backgroundColor = NSColor.white.withAlphaComponent(0.26).cgColor
        hoverFillLayer.opacity = 0

        thumbLayer.backgroundColor = NSColor.white.cgColor
        thumbLayer.shadowColor = NSColor.black.cgColor
        thumbLayer.shadowOpacity = 0.38
        thumbLayer.shadowRadius = 2.0
        thumbLayer.shadowOffset = CGSize(width: 0, height: -0.8)

        let monoFont = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold)
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        for tl in [leftTimeLayer, rightTimeLayer] {
            tl.font = monoFont
            tl.fontSize = 9.5
            tl.contentsScale = scale
            tl.truncationMode = .none
            tl.isWrapped = false
            tl.string = "0:00"
        }
        leftTimeLayer.alignmentMode = .left
        rightTimeLayer.alignmentMode = .right

        layer?.addSublayer(trackLayer)
        layer?.addSublayer(hoverFillLayer)
        layer?.addSublayer(fillLayer)
        layer?.addSublayer(thumbLayer)
        layer?.addSublayer(leftTimeLayer)
        layer?.addSublayer(rightTimeLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let m = globalMouseUpMonitor { NSEvent.removeMonitor(m) }
        if let m = localMouseUpMonitor { NSEvent.removeMonitor(m) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea { removeTrackingArea(ta) }
        let ta = NSTrackingArea(
            rect: CGRect(x: 0, y: 0, width: bounds.width, height: 26),
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingArea = ta
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            endDragIfNeeded(commitSeek: false)
            displayLink?.invalidate()
            displayLink = nil
        } else {
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            leftTimeLayer.contentsScale = scale
            rightTimeLayer.contentsScale = scale
            ensureLinkState()
            renderNow(dt: 1.0 / 60.0)
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let labelY: CGFloat = 20
        let labelH: CGFloat = 13
        let halfW = bounds.width * 0.5
        leftTimeLayer.frame = CGRect(x: 0, y: labelY, width: halfW, height: labelH)
        rightTimeLayer.frame = CGRect(x: halfW, y: labelY, width: halfW, height: labelH)
        CATransaction.commit()
        if displayLink?.isPaused != false {
            renderNow(dt: 1.0 / 60.0)
        }
    }

    func configure(
        media: MediaMonitor,
        fillColor: NSColor,
        idleTrackOpacity: Double,
        timestampOpacity: Double,
        barHeightIdle: CGFloat,
        barHeightActive: CGFloat,
        isActive: Bool
    ) {
        self.media = media
        self.fillColor = fillColor
        self.idleTrackOpacity = idleTrackOpacity
        self.timestampOpacity = timestampOpacity
        self.barHeightIdle = barHeightIdle
        self.barHeightActive = barHeightActive
        self.isActive = isActive
        self.lastDraggingColorState = nil

        ensureLinkState()
        // Never interrupt an active VSync CADisplayLink with an off-VSync draw!
        if displayLink?.isPaused != false {
            renderNow(dt: 1.0 / 60.0)
        }
    }

    // MARK: - YouTube-Smooth 120Hz Direct Mouse Tracking (Trackpad Tap-Drag, 3-Finger Drag & Click-Hold)

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        hoverFraction = fractionFromCurrentCursor()
        NSCursor.pointingHand.set()
        ensureLinkState()
    }

    override func mouseMoved(with event: NSEvent) {
        guard isHovering, !isDragging else { return }
        hoverFraction = fractionFromCurrentCursor()
        if displayLink?.isPaused != false {
            renderNow(dt: 1.0 / 60.0)
        }
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        if !isDragging {
            NSCursor.arrow.set()
        }
        ensureLinkState()
    }

    override func mouseDown(with event: NSEvent) {
        guard let media, media.state.hasActiveTrack, media.state.duration > 0 else { return }
        let localPt = convert(event.locationInWindow, from: nil)
        guard localPt.y <= 30 else { return }

        isDragging = true
        hadHardwareButtonAtMouseDown = (NSEvent.pressedMouseButtons & 1) != 0
        lastDragEventAt = CACurrentMediaTime()
        dragFraction = fractionFromCurrentCursor()
        hoverFraction = dragFraction
        if !hasInitVisualFrac {
            curVisualFrac = CGFloat(dragFraction)
            hasInitVisualFrac = true
        }
        media.isScrubbing = true
        media.liveScrubFraction = dragFraction

        installMouseUpMonitors()
        ensureLinkState()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        lastDragEventAt = CACurrentMediaTime()
        dragFraction = fractionFromCurrentCursor()
        hoverFraction = dragFraction
        media?.liveScrubFraction = dragFraction
    }

    override func mouseUp(with event: NSEvent) {
        endDragIfNeeded(commitSeek: true)
    }

    private func installMouseUpMonitors() {
        removeMouseUpMonitors()
        globalMouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.endDragIfNeeded(commitSeek: true)
            }
        }
        localMouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.endDragIfNeeded(commitSeek: true)
            }
            return event
        }
    }

    private func removeMouseUpMonitors() {
        if let m = globalMouseUpMonitor {
            NSEvent.removeMonitor(m)
            globalMouseUpMonitor = nil
        }
        if let m = localMouseUpMonitor {
            NSEvent.removeMonitor(m)
            localMouseUpMonitor = nil
        }
    }

    private func endDragIfNeeded(commitSeek: Bool) {
        guard isDragging else { return }
        removeMouseUpMonitors()
        let finalFrac = fractionFromCurrentCursor()
        dragFraction = finalFrac
        hoverFraction = finalFrac
        isDragging = false
        hadHardwareButtonAtMouseDown = false

        if commitSeek {
            media?.seek(to: finalFrac)
        }
        media?.liveScrubFraction = nil
        media?.isScrubbing = false
        if !isHovering { NSCursor.arrow.set() }
        ensureLinkState()
    }

    /// Reads exact live screen cursor position directly -> immune to non-key NSPanel `mouseDragged` throttling!
    private func fractionFromCurrentCursor() -> Double {
        guard let win = window, bounds.width > 1 else { return dragFraction }
        let winPt = win.convertPoint(fromScreen: NSEvent.mouseLocation)
        let local = convert(winPt, from: nil)
        return max(0.0, min(1.0, Double(local.x / bounds.width)))
    }

    // MARK: - 120fps Hardware VSync CADisplayLink

    private func ensureLinkState() {
        let state = media?.state ?? MediaState()
        let playing = state.isPlaying && state.duration > 0
        let targetFrac = CGFloat(isDragging ? dragFraction : state.interpolatedProgress(at: Date()))
        let visualGliding = hasInitVisualFrac && abs(targetFrac - curVisualFrac) > 0.0008
        let hoverAnimating = abs(curHoverMix - ((isHovering || isDragging) ? 1 : 0)) > 0.004
        let dragAnimating = abs(curDragMix - (isDragging ? 1 : 0)) > 0.004
        let shouldTick = isActive && window != nil && (playing || isDragging || isHovering || visualGliding || hoverAnimating || dragAnimating)

        if shouldTick {
            let wasPaused = (displayLink == nil || displayLink?.isPaused == true)
            if displayLink == nil {
                let link = self.displayLink(target: self, selector: #selector(step(_:)))
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
            if wasPaused {
                lastFrameTime = 0
                displayLink?.isPaused = false
            }
        } else {
            displayLink?.isPaused = true
        }
    }

    @objc private func step(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt: CGFloat = (lastFrameTime == 0)
            ? (1.0 / 60.0)
            : CGFloat(min(1.0 / 30.0, max(1.0 / 240.0, now - lastFrameTime)))
        lastFrameTime = now

        // While dragging: sample hardware cursor on EVERY VSync tick.
        // Only use pressedMouseButtons fallback when the drag started with a physical button press
        // AND no mouseDragged arrived recently (so MacBook Tap-to-Drag / 3-Finger Drag NEVER auto-cancels!).
        if isDragging {
            if hadHardwareButtonAtMouseDown && (NSEvent.pressedMouseButtons & 1) == 0 && (CACurrentMediaTime() - lastDragEventAt) > 0.20 {
                endDragIfNeeded(commitSeek: true)
                return
            }
            let frac = fractionFromCurrentCursor()
            dragFraction = frac
            hoverFraction = frac
            media?.liveScrubFraction = frac
        } else if isHovering {
            hoverFraction = fractionFromCurrentCursor()
        }

        let targetHover: CGFloat = (isHovering || isDragging) ? 1.0 : 0.0
        let targetDrag: CGFloat = isDragging ? 1.0 : 0.0
        let k = 1.0 - exp(-dt * 20.0)
        curHoverMix += (targetHover - curHoverMix) * k
        curDragMix += (targetDrag - curDragMix) * k
        if abs(curHoverMix - targetHover) < 0.004 { curHoverMix = targetHover }
        if abs(curDragMix - targetDrag) < 0.004 { curDragMix = targetDrag }

        let visualStillGliding = renderNow(dt: dt)

        let playing = media?.state.isPlaying == true && (media?.state.duration ?? 0) > 0
        if !playing && !isDragging && !isHovering && !visualStillGliding && curHoverMix == targetHover && curDragMix == targetDrag {
            link.isPaused = true
        }
    }

    @discardableResult
    private func renderNow(dt: CGFloat) -> Bool {
        guard bounds.width > 4 else { return false }
        let state = media?.state ?? MediaState()
        let nowDate = Date()
        let trackIdentity = "\(state.source.rawValue)|\(state.title)|\(Int(state.duration))"
        let trackChanged = (trackIdentity != lastTrackIdentity)
        if trackChanged {
            lastTrackIdentity = trackIdentity
        }

        let targetPos = isDragging ? (dragFraction * state.duration) : state.interpolatedPosition(at: nowDate)
        let targetFrac = CGFloat(isDragging ? dragFraction : state.interpolatedProgress(at: nowDate))
        var stillGliding = false

        if !hasInitVisualFrac || (trackChanged && !isDragging) {
            curVisualFrac = targetFrac
            hasInitVisualFrac = true
            isGlidingToTarget = false
        } else if isDragging {
            isGlidingToTarget = false
            // Ultra-responsive sub-pixel follower (rate 38 -> ~26ms): eliminates 60Hz/90Hz trackpad HID
            // step jitter so scrubbing glides like silk while staying glued directly under the cursor!
            let diff = targetFrac - curVisualFrac
            if abs(diff) > 0.0003 {
                curVisualFrac += diff * (1.0 - exp(-dt * 38.0))
                stillGliding = true
            } else {
                curVisualFrac = targetFrac
            }
        } else {
            let diff = targetFrac - curVisualFrac
            if abs(diff) > 0.003 {
                isGlidingToTarget = true
            }
            if isGlidingToTarget {
                if abs(diff) > 0.0003 {
                    // Smooth straight-ahead glide on click jumps, release settles, or ←/→ arrow seeks (ANY distance!)
                    curVisualFrac += diff * (1.0 - exp(-dt * 18.0))
                    stillGliding = true
                } else {
                    curVisualFrac = targetFrac
                    isGlidingToTarget = false
                }
            } else {
                // Pure constant-velocity linear forward advance during normal playback (zero speed-bump wobble!)
                curVisualFrac = targetFrac
            }
        }

        let w = bounds.width
        let barCenterY: CGFloat = 9.0
        let barH = barHeightIdle + (barHeightActive - barHeightIdle) * curHoverMix
        let thumbD: CGFloat = 8.0 + 3.0 * curHoverMix + 2.5 * curDragMix
        let fillW = max(0, min(w, w * curVisualFrac))
        let hoverW = max(0, min(w, w * CGFloat(hoverFraction)))
        let thumbX = max(thumbD * 0.5, min(w - thumbD * 0.5, fillW))
        let trackAlpha = CGFloat(idleTrackOpacity) + 0.08 * curHoverMix

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        trackLayer.position = CGPoint(x: 0, y: barCenterY)
        trackLayer.bounds = CGRect(x: 0, y: 0, width: w, height: barH)
        trackLayer.cornerRadius = barH * 0.5
        trackLayer.backgroundColor = NSColor.white.withAlphaComponent(trackAlpha).cgColor

        // YouTube-style soft white ghost preview bar up to cursor while hovering
        let showGhost = (isHovering && !isDragging && state.hasActiveTrack && state.duration > 0)
        hoverFillLayer.position = CGPoint(x: 0, y: barCenterY)
        hoverFillLayer.bounds = CGRect(x: 0, y: 0, width: hoverW, height: barH)
        hoverFillLayer.cornerRadius = barH * 0.5
        hoverFillLayer.opacity = showGhost ? Float(curHoverMix) : 0.0

        fillLayer.position = CGPoint(x: 0, y: barCenterY)
        fillLayer.bounds = CGRect(x: 0, y: 0, width: fillW, height: barH)
        fillLayer.cornerRadius = barH * 0.5
        fillLayer.backgroundColor = fillColor.cgColor

        if abs(thumbD - lastThumbD) > 0.01 {
            lastThumbD = thumbD
            let thumbBounds = CGRect(x: 0, y: 0, width: thumbD, height: thumbD)
            thumbLayer.bounds = thumbBounds
            thumbLayer.cornerRadius = thumbD * 0.5
            thumbLayer.shadowPath = CGPath(ellipseIn: thumbBounds, transform: nil)
        }
        thumbLayer.position = CGPoint(x: thumbX, y: barCenterY)

        // Update CATextLayer timestamps ONLY when whole second changes (zero NSView redraws!)
        let displayPos = isDragging ? (Double(curVisualFrac) * state.duration) : targetPos
        let secInt = max(0, Int(displayPos))
        let durInt = max(0, Int(state.duration))
        if secInt != lastDisplayedSec {
            lastDisplayedSec = secInt
            leftTimeLayer.string = MediaState.formatTime(Double(secInt))
        }
        if durInt != lastDisplayedDur {
            lastDisplayedDur = durInt
            rightTimeLayer.string = MediaState.formatTime(Double(durInt))
        }
        if lastDraggingColorState != isDragging {
            lastDraggingColorState = isDragging
            leftTimeLayer.foregroundColor = (isDragging
                ? NSColor.white
                : NSColor.white.withAlphaComponent(CGFloat(timestampOpacity))).cgColor
            rightTimeLayer.foregroundColor = NSColor.white.withAlphaComponent(CGFloat(timestampOpacity)).cgColor
        }

        CATransaction.commit()
        return stillGliding
    }
}

// MARK: - Subtle Per-Track Lyrics Sync Offset Nudger (-0.5s / 0s / +0.5s)

struct LyricsOffsetPillView: View {
    var lyrics: LyricsService
    var compact: Bool = true
    @State private var isHovering = false

    private var hasOffset: Bool {
        abs(lyrics.currentTrackOffset) >= 0.05
    }

    private var formattedOffset: String {
        let v = lyrics.currentTrackOffset
        if abs(v) < 0.05 { return "0.0s" }
        let sign = v > 0 ? "+" : ""
        return String(format: "%@%.1fs", sign, v)
    }

    var body: some View {
        HStack(spacing: compact ? 2 : 4) {
            Button {
                lyrics.nudgeCurrentTrackOffset(by: -0.5)
            } label: {
                Text("−0.5")
                    .font(.system(size: compact ? 8.5 : 10.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.90))
                    .padding(.horizontal, compact ? 4.5 : 7)
                    .padding(.vertical, compact ? 2.5 : 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Lùi lời -0.5s (khi lời chạy sớm hơn nhạc / MV có intro)")

            Button {
                if hasOffset {
                    lyrics.resetCurrentTrackOffset()
                }
            } label: {
                Text(formattedOffset)
                    .font(.system(size: compact ? 8.5 : 10.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(hasOffset ? Color(red: 0.42, green: 0.94, blue: 0.68) : .white.opacity(0.55))
                    .padding(.horizontal, compact ? 3 : 5)
                    .padding(.vertical, compact ? 2.5 : 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(hasOffset ? "Bấm để đặt lại độ lệch về 0.0s" : "Độ lệch lời bài hát (tự nhớ theo từng bài)")

            Button {
                lyrics.nudgeCurrentTrackOffset(by: 0.5)
            } label: {
                Text("+0.5")
                    .font(.system(size: compact ? 8.5 : 10.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.90))
                    .padding(.horizontal, compact ? 4.5 : 7)
                    .padding(.vertical, compact ? 2.5 : 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Đẩy lời +0.5s (khi lời chạy chậm hơn nhạc)")
        }
        .padding(.horizontal, compact ? 3 : 4)
        .background(
            Capsule()
                .fill(Color.black.opacity(isHovering ? 0.62 : 0.38))
        )
        .overlay(
            Capsule()
                .stroke(
                    hasOffset ? Color(red: 0.42, green: 0.94, blue: 0.68).opacity(0.38) : Color.white.opacity(0.18),
                    lineWidth: 0.7
                )
        )
        .opacity(isHovering ? 0.98 : (hasOffset ? 0.86 : 0.34))
        .animation(.easeOut(duration: 0.16), value: isHovering)
        .animation(.easeOut(duration: 0.16), value: hasOffset)
        .onHover { isHovering = $0 }
    }
}
