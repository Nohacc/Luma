import AppKit
import CoreText
import SwiftUI

// MARK: - Pre-Rasterized Retina CoreText Lyric Row Layer (Drawn ONCE -> Zero Re-Rasterization Jitter!)

private final class LyricRowLayer: CALayer {
    private var attributedText: NSAttributedString
    private var cachedFramesetter: CTFramesetter?

    init(text: String, font: NSFont, scale: CGFloat) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineHeightMultiple = 1.12

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph
        ]
        self.attributedText = NSAttributedString(string: text, attributes: attrs)
        self.cachedFramesetter = CTFramesetterCreateWithAttributedString(self.attributedText as CFAttributedString)
        super.init()

        contentsScale = scale
        isGeometryFlipped = false // Native bottom-up CoreText coordinates -> razor-sharp upright text!
        needsDisplayOnBoundsChange = true
        actions = [
            "position": NSNull(),
            "bounds": NSNull(),
            "opacity": NSNull(),
            "transform": NSNull(),
            "contents": NSNull()
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func measureHeight(forWidth width: CGFloat) -> CGFloat {
        guard width > 10, let framesetter = cachedFramesetter else { return 20 }
        let constraint = CGSize(width: width, height: .greatestFiniteMagnitude)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: 0),
            nil,
            constraint,
            nil
        )
        return ceil(suggested.height) + 2
    }

    override func draw(in ctx: CGContext) {
        guard let framesetter = cachedFramesetter, bounds.width > 4, bounds.height > 4 else { return }
        ctx.saveGState()
        // Parent `contentLayer` is geometry-flipped (top-down), so CoreAnimation delivers a flipped CTM.
        // Flip back to native bottom-up CoreText coordinates whenever `contentsAreFlipped()` is true!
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

// MARK: - 100% Native 120fps CADisplayLink + CALayer Lyrics View (Spotify / Apple Music Grade!)

/// Pure native AppKit/CoreAnimation lyrics engine:
/// - Renders each lyric line ONCE into a Retina `@2x` `LyricRowLayer` -> ZERO CoreText re-rasterization or neighbor jitter!
/// - Scrolls ONE single `contentLayer.position.y` via a critically-damped 120fps `CADisplayLink` spring!
/// - Smoothly eases every row's GPU `opacity` in the exact same `CADisplayLink` frame!
/// - Supports Spotify-style intro positioning (Line 0 rests at optical center before vocals start, then lights up & rises!)
/// - Polls live `media.state.interpolatedPosition` internally with ZERO SwiftUI re-renders!
/// - Auto-pauses `CADisplayLink` & timer when settled or inactive -> 0.0% idle CPU!
struct SmoothLyricsView: NSViewRepresentable {
    var media: MediaMonitor
    var lyrics: LyricsService
    let lines: [LyricLine]
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let horizontalPadding: CGFloat
    let isActive: Bool
    let isDraggingScrubber: Bool
    let dragFraction: Double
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
            isDraggingScrubber: isDraggingScrubber,
            dragFraction: dragFraction,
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
            isDraggingScrubber: isDraggingScrubber,
            dragFraction: dragFraction,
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
    private var isDraggingScrubber: Bool = false
    private var dragFraction: Double = 0
    private var onSeekToSeconds: ((Double) -> Void)?

    private var rowLayers: [LyricRowLayer] = []
    private var rowMidYs: [CGFloat] = []
    private var rowFrames: [CGRect] = []
    private var rowCurOpacities: [Float] = []
    private var rowTargetOpacities: [Float] = []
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
    private var syncTimer: Timer?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true

        // Note: `NativeLyricsNSView.isFlipped == true` already flips `self.layer` once (top-down).
        // Keep child container layers at default `isGeometryFlipped = false` so coordinates stay cleanly top-down!
        viewportLayer.masksToBounds = true
        viewportLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull()
        ]
        layer?.addSublayer(viewportLayer)

        contentLayer.anchorPoint = CGPoint(x: 0, y: 0)
        contentLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull()
        ]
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
        fadeMaskLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull()
        ]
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
                r.contentsScale = scale
                r.setNeedsDisplay()
            }
            updateSyncTimer()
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
            updateTargets(snapImmediately: !hasInitializedScroll)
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
        isDraggingScrubber: Bool,
        dragFraction: Double,
        onSeekToSeconds: @escaping (Double) -> Void
    ) {
        self.media = media
        self.lyrics = lyrics
        self.onSeekToSeconds = onSeekToSeconds
        self.isDraggingScrubber = isDraggingScrubber
        self.dragFraction = dragFraction

        let contentChanged =
            self.lines.count != lines.count ||
            self.lines.first?.text != lines.first?.text ||
            self.lines.last?.text != lines.last?.text ||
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

        refreshActiveLineFromMedia(snapImmediately: !hasInitializedScroll || isDraggingScrubber)

        if activeChanged {
            updateSyncTimer()
            if !isActive {
                displayLink?.isPaused = true
            } else {
                ensureDisplayLinkRunning()
            }
        } else {
            updateSyncTimer()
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
                    onSeekToSeconds?(t)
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
        rowCurOpacities.removeAll(keepingCapacity: true)
        rowTargetOpacities.removeAll(keepingCapacity: true)

        let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0

        for line in lines {
            let row = LyricRowLayer(text: line.text, font: font, scale: scale)
            row.opacity = 0.55
            contentLayer.addSublayer(row)
            rowLayers.append(row)
            rowCurOpacities.append(0.55)
            rowTargetOpacities.append(0.55)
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
        for (idx, row) in rowLayers.enumerated() {
            let h = row.measureHeight(forWidth: textWidth)
            let frame = CGRect(x: horizontalPadding, y: y, width: textWidth, height: h)
            row.frame = frame
            row.setNeedsDisplay()
            rowFrames.append(frame)
            rowMidYs.append(frame.midY)
            y += h + lineSpacing
            _ = idx
        }
        totalContentHeight = max(0, y - lineSpacing)
        contentLayer.bounds = CGRect(x: 0, y: 0, width: width, height: max(bounds.height, totalContentHeight))
        CATransaction.commit()
    }

    // MARK: - Live Millisecond Sync (Zero SwiftUI Overhead)

    private func updateSyncTimer() {
        let shouldPoll = isActive && window != nil && !lines.isEmpty
        if shouldPoll {
            if syncTimer == nil {
                syncTimer = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.refreshActiveLineFromMedia(snapImmediately: false)
                    }
                }
            }
        } else {
            syncTimer?.invalidate()
            syncTimer = nil
        }
    }

    private func refreshActiveLineFromMedia(snapImmediately: Bool) {
        guard let media, let lyrics, !lines.isEmpty else { return }
        let pos: Double
        if isDraggingScrubber {
            pos = dragFraction * media.state.duration
        } else {
            pos = media.state.interpolatedPosition(at: Date())
        }
        let nextIdx = lyrics.activeLineIndex(at: pos, duration: media.state.duration)
        if nextIdx != activeIdx || snapImmediately || !hasInitializedScroll {
            activeIdx = nextIdx
            updateTargets(snapImmediately: snapImmediately)
        }
    }

    private func updateTargets(snapImmediately: Bool) {
        guard bounds.height > 10, !rowMidYs.isEmpty else { return }

        // Spotify-style intro & playback positioning:
        // - During song intro (`activeIdx == nil`), Line 0 rests cleanly in the vertical MIDDLE (52%)
        //   with open breathing room above it, softly dimmed — ready to light up and glide upward!
        // - Once singing starts (`activeIdx == 0, 1, 2...`), the active line brightens to 100% and
        //   glides smoothly upward to optical center (42%)!
        let focusIdx = min(rowMidYs.count - 1, max(0, activeIdx ?? 0))
        let focusY = rowMidYs[focusIdx]
        let anchorRatio: CGFloat = (activeIdx == nil) ? 0.52 : 0.42
        targetScrollY = (bounds.height * anchorRatio) - focusY

        for idx in 0..<rowTargetOpacities.count {
            rowTargetOpacities[idx] = desiredOpacity(for: idx, activeIdx: activeIdx)
        }

        if snapImmediately {
            hasInitializedScroll = true
            curScrollY = targetScrollY + userScrollOffset
            velScrollY = 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contentLayer.position = CGPoint(x: 0, y: curScrollY)
            for idx in 0..<rowLayers.count {
                let op = rowTargetOpacities[idx]
                rowCurOpacities[idx] = op
                rowLayers[idx].opacity = op
            }
            CATransaction.commit()
        } else {
            hasInitializedScroll = true
            ensureDisplayLinkRunning()
        }
    }

    private func desiredOpacity(for idx: Int, activeIdx: Int?) -> Float {
        guard let active = activeIdx else {
            // Song intro (Spotify look): all lines softly dimmed (Line 0 waiting to ignite at center)
            if idx == 0 { return 0.58 }
            if idx == 1 { return 0.46 }
            if idx == 2 { return 0.36 }
            return 0.26
        }
        if idx == active { return 1.0 }
        let dist = abs(idx - active)
        if idx < active {
            // Already sung lines fade smoothly out above
            if dist == 1 { return 0.34 }
            if dist == 2 { return 0.22 }
            return 0.14
        } else {
            // Upcoming lines softly readable below (not too faint)
            if dist == 1 { return 0.62 }
            if dist == 2 { return 0.50 }
            if dist == 3 { return 0.38 }
            return 0.24
        }
    }

    // MARK: - 120fps CADisplayLink Critically-Damped Spring Engine

    private func ensureDisplayLinkRunning() {
        guard isActive, window != nil, !rowLayers.isEmpty else {
            displayLink?.isPaused = true
            return
        }
        if displayLink == nil {
            let link = self.displayLink(target: self, selector: #selector(stepFrame(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        lastFrameTime = 0
        displayLink?.isPaused = false
    }

    private func stopLoops() {
        displayLink?.invalidate()
        displayLink = nil
        syncTimer?.invalidate()
        syncTimer = nil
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

        // Smooth manual trackpad scroll offset
        userScrollOffset += (targetUserScrollOffset - userScrollOffset) * (1.0 - exp(-dt * 18.0))
        let desiredY = targetScrollY + userScrollOffset

        // Critically-damped harmonic spring for silky Apple Music / Spotify vertical glide (2 substeps)
        let stiffness: CGFloat = 155.0
        let damping: CGFloat = 24.5
        let subDt = dt * 0.5
        for _ in 0..<2 {
            let accel = -stiffness * (curScrollY - desiredY) - damping * velScrollY
            velScrollY += accel * subDt
            curScrollY += velScrollY * subDt
        }

        // Smooth GPU opacity interpolation per row in the EXACT same VSync frame!
        let opFactor = Float(1.0 - exp(-dt * 11.0))
        var maxOpDelta: Float = 0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.position = CGPoint(x: 0, y: curScrollY)
        for idx in 0..<rowLayers.count {
            let target = rowTargetOpacities[idx]
            let cur = rowCurOpacities[idx]
            let diff = target - cur
            if abs(diff) > 0.002 {
                let next = cur + diff * opFactor
                rowCurOpacities[idx] = next
                rowLayers[idx].opacity = next
                maxOpDelta = max(maxOpDelta, abs(target - next))
            } else if cur != target {
                rowCurOpacities[idx] = target
                rowLayers[idx].opacity = target
            }
        }
        CATransaction.commit()

        let scrollSettled =
            abs(curScrollY - desiredY) < 0.12 &&
            abs(velScrollY) < 0.25 &&
            abs(userScrollOffset - targetUserScrollOffset) < 0.12

        if scrollSettled && maxOpDelta < 0.003 {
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

// MARK: - Native 120fps Sub-Pixel CADisplayLink Progress Scrubber (Works Even in Non-Key NSPanel!)

/// 100% Native AppKit `CALayer` + `CADisplayLink` continuous sub-pixel progress bar & timestamps.
/// Unlike SwiftUI `TimelineView(.animation)` (which macOS throttles to ~1fps inside non-key `NSPanel`s),
/// `CADisplayLink` runs locked to 120Hz VSync for silky sub-pixel motion and pauses automatically at 0% idle CPU!
struct LiveProgressScrubberView: View {
    var media: MediaMonitor
    let fillColor: Color
    let idleTrackOpacity: Double
    let timestampOpacity: Double
    let barHeightIdle: CGFloat
    let barHeightActive: CGFloat
    var isActive: Bool = true
    var onDragFractionChanged: ((Bool, Double) -> Void)? = nil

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
            hasActiveTrack: media.state.hasActiveTrack,
            onDragFractionChanged: onDragFractionChanged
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
    let onDragFractionChanged: ((Bool, Double) -> Void)?

    func makeNSView(context: Context) -> NativeProgressScrubberNSView {
        let view = NativeProgressScrubberNSView()
        view.configure(
            media: media,
            fillColor: fillNSColor,
            idleTrackOpacity: idleTrackOpacity,
            timestampOpacity: timestampOpacity,
            barHeightIdle: barHeightIdle,
            barHeightActive: barHeightActive,
            isActive: isActive,
            onDragFractionChanged: onDragFractionChanged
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
            isActive: isActive,
            onDragFractionChanged: onDragFractionChanged
        )
    }
}

@MainActor
private final class NativeProgressScrubberNSView: NSView {
    private let trackLayer = CALayer()
    private let fillLayer = CALayer()
    private let thumbLayer = CALayer()
    private let leftLabel = NSTextField(labelWithString: "0:00")
    private let rightLabel = NSTextField(labelWithString: "0:00")

    private weak var media: MediaMonitor?
    private var fillColor: NSColor = .white
    private var idleTrackOpacity: Double = 0.18
    private var timestampOpacity: Double = 0.55
    private var barHeightIdle: CGFloat = 4.0
    private var barHeightActive: CGFloat = 6.5
    private var isActive: Bool = true
    private var onDragFractionChanged: ((Bool, Double) -> Void)?

    private var isHovering: Bool = false
    private var isDragging: Bool = false
    private var dragFraction: Double = 0
    private var curHoverMix: CGFloat = 0
    private var curDragMix: CGFloat = 0
    private var lastDisplayedSec: Int = -1
    private var lastDisplayedDur: Int = -1
    private var trackingArea: NSTrackingArea?

    private var displayLink: CADisplayLink?
    private var lastFrameTime: CFTimeInterval = 0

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
            "opacity": NSNull()
        ]
        trackLayer.actions = noAnim
        fillLayer.actions = noAnim
        thumbLayer.actions = noAnim

        thumbLayer.backgroundColor = NSColor.white.cgColor
        thumbLayer.shadowColor = NSColor.black.cgColor
        thumbLayer.shadowOpacity = 0.42
        thumbLayer.shadowRadius = 2.5
        thumbLayer.shadowOffset = CGSize(width: 0, height: -1)

        layer?.addSublayer(trackLayer)
        layer?.addSublayer(fillLayer)
        layer?.addSublayer(thumbLayer)

        let monoFont = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold)
        for lbl in [leftLabel, rightLabel] {
            lbl.font = monoFont
            lbl.isBezeled = false
            lbl.drawsBackground = false
            lbl.isEditable = false
            lbl.isSelectable = false
            lbl.lineBreakMode = .byClipping
            addSubview(lbl)
        }
        leftLabel.alignment = .left
        rightLabel.alignment = .right
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea { removeTrackingArea(ta) }
        let ta = NSTrackingArea(
            rect: CGRect(x: 0, y: 0, width: bounds.width, height: 22),
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingArea = ta
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            displayLink?.invalidate()
            displayLink = nil
        } else {
            ensureLinkState()
            renderNow()
        }
    }

    override func layout() {
        super.layout()
        let labelY: CGFloat = 20
        let labelH: CGFloat = 13
        let halfW = bounds.width * 0.5
        leftLabel.frame = CGRect(x: 0, y: labelY, width: halfW, height: labelH)
        rightLabel.frame = CGRect(x: halfW, y: labelY, width: halfW, height: labelH)
        renderNow()
    }

    func configure(
        media: MediaMonitor,
        fillColor: NSColor,
        idleTrackOpacity: Double,
        timestampOpacity: Double,
        barHeightIdle: CGFloat,
        barHeightActive: CGFloat,
        isActive: Bool,
        onDragFractionChanged: ((Bool, Double) -> Void)?
    ) {
        self.media = media
        self.fillColor = fillColor
        self.idleTrackOpacity = idleTrackOpacity
        self.timestampOpacity = timestampOpacity
        self.barHeightIdle = barHeightIdle
        self.barHeightActive = barHeightActive
        self.isActive = isActive
        self.onDragFractionChanged = onDragFractionChanged

        ensureLinkState()
        renderNow()
    }

    // MARK: - Mouse Hover & Scrubbing

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        NSCursor.pointingHand.set()
        ensureLinkState()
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
        guard localPt.y <= 22 else { return }

        isDragging = true
        media.isScrubbing = true
        dragFraction = fraction(for: event)
        onDragFractionChanged?(true, dragFraction)
        ensureLinkState()
        renderNow()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        dragFraction = fraction(for: event)
        onDragFractionChanged?(true, dragFraction)
        renderNow()
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        let finalFrac = fraction(for: event)
        dragFraction = finalFrac
        isDragging = false
        media?.seek(to: finalFrac)
        media?.isScrubbing = false
        onDragFractionChanged?(false, finalFrac)
        if !isHovering { NSCursor.arrow.set() }
        ensureLinkState()
        renderNow()
    }

    private func fraction(for event: NSEvent) -> Double {
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.width > 1 else { return 0 }
        return max(0, min(1, Double(local.x / bounds.width)))
    }

    // MARK: - 120fps VSync CADisplayLink

    private func ensureLinkState() {
        let playing = media?.state.isPlaying == true && (media?.state.duration ?? 0) > 0
        let hoverAnimating = abs(curHoverMix - ((isHovering || isDragging) ? 1 : 0)) > 0.005
        let dragAnimating = abs(curDragMix - (isDragging ? 1 : 0)) > 0.005
        let shouldTick = isActive && window != nil && (playing || hoverAnimating || dragAnimating)

        if shouldTick {
            if displayLink == nil {
                let link = self.displayLink(target: self, selector: #selector(step(_:)))
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
            lastFrameTime = 0
            displayLink?.isPaused = false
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

        let targetHover: CGFloat = (isHovering || isDragging) ? 1.0 : 0.0
        let targetDrag: CGFloat = isDragging ? 1.0 : 0.0
        let k = 1.0 - exp(-dt * 16.0)
        curHoverMix += (targetHover - curHoverMix) * k
        curDragMix += (targetDrag - curDragMix) * k
        if abs(curHoverMix - targetHover) < 0.004 { curHoverMix = targetHover }
        if abs(curDragMix - targetDrag) < 0.004 { curDragMix = targetDrag }

        renderNow()

        let playing = media?.state.isPlaying == true && (media?.state.duration ?? 0) > 0
        if !playing && curHoverMix == targetHover && curDragMix == targetDrag {
            link.isPaused = true
        }
    }

    private func renderNow() {
        guard bounds.width > 4 else { return }
        let state = media?.state ?? MediaState()
        let nowDate = Date()
        let livePos = isDragging ? (dragFraction * state.duration) : state.interpolatedPosition(at: nowDate)
        let liveFrac = CGFloat(isDragging ? dragFraction : state.interpolatedProgress(at: nowDate))

        let w = bounds.width
        let barCenterY: CGFloat = 9.0
        let barH = barHeightIdle + (barHeightActive - barHeightIdle) * curHoverMix
        let thumbD: CGFloat = 8.0 + 3.0 * curHoverMix + 2.0 * curDragMix
        let fillW = max(0, min(w, w * liveFrac))
        let thumbX = max(thumbD * 0.5, min(w - thumbD * 0.5, fillW))
        let trackAlpha = CGFloat(idleTrackOpacity) + 0.08 * curHoverMix

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        trackLayer.frame = CGRect(x: 0, y: barCenterY - barH * 0.5, width: w, height: barH)
        trackLayer.cornerRadius = barH * 0.5
        trackLayer.backgroundColor = NSColor.white.withAlphaComponent(trackAlpha).cgColor

        fillLayer.frame = CGRect(x: 0, y: barCenterY - barH * 0.5, width: fillW, height: barH)
        fillLayer.cornerRadius = barH * 0.5
        fillLayer.backgroundColor = fillColor.cgColor

        thumbLayer.bounds = CGRect(x: 0, y: 0, width: thumbD, height: thumbD)
        thumbLayer.position = CGPoint(x: thumbX, y: barCenterY)
        thumbLayer.cornerRadius = thumbD * 0.5

        CATransaction.commit()

        // Update timestamp labels ONLY when the whole second changes (1x/sec -> 0% overhead)
        let secInt = max(0, Int(livePos))
        let durInt = max(0, Int(state.duration))
        if secInt != lastDisplayedSec {
            lastDisplayedSec = secInt
            leftLabel.stringValue = MediaState.formatTime(Double(secInt))
        }
        if durInt != lastDisplayedDur {
            lastDisplayedDur = durInt
            rightLabel.stringValue = MediaState.formatTime(Double(durInt))
        }
        leftLabel.textColor = isDragging
            ? NSColor.white
            : NSColor.white.withAlphaComponent(CGFloat(timestampOpacity))
        rightLabel.textColor = NSColor.white.withAlphaComponent(CGFloat(timestampOpacity))
    }
}
