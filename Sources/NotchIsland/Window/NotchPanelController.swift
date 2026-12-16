import AppKit
@preconcurrency import ApplicationServices
import Observation
import QuartzCore
import SwiftUI

@MainActor
@Observable
final class NotchViewModel {
    static let shared = NotchViewModel()

    var isExpanded: Bool = false
    var isPinned: Bool = false
    var selectedTab: NotchTab = .music
    var hasPhysicalNotch: Bool = true
    var physicalNotchWidth: CGFloat = 196
    var physicalNotchHeight: CGFloat = 32
    var isModalOpen: Bool = false
    var isDropTargeted: Bool = false
    var isHiddenForFullscreen: Bool = false
    var isCameraMirrorOpen: Bool = false

    let canvasWidth: CGFloat = 620
    let canvasHeight: CGFloat = 320

    var expandedWidth: CGFloat { 564 }

    var expandedHeight: CGFloat {
        let topClearance = hasPhysicalNotch ? min(physicalNotchHeight, 32) : 14
        return topClearance + (isCameraMirrorOpen ? 256 : 228)
    }

    var collapsedLeftWingWidth: CGFloat {
        let overlapMode = MenuBarOverlapDetector.shared.leftWingMode
        if MediaMonitor.shared.state.hasActiveTrack {
            return overlapMode.width
        }
        // State 1 (Idle Ambient Notch): symmetric snug wing with Luma emblem + emerald dot
        // (automatically retracts to 0px in Chrome / long menu bar apps!)
        guard AppSettings.shared.showIdleAmbientWings else { return 0 }
        switch overlapMode {
        case .full: return 50
        case .compact: return 38
        case .hidden: return 0
        }
    }

    var collapsedRightWingWidth: CGFloat {
        let hasTrack = MediaMonitor.shared.state.hasActiveTrack
        let hasWave = hasTrack && AppSettings.shared.showMediaVisualizer
        if let exam = ExamStore.shared.upcomingExams.first {
            let text = exam.compactPillText()
            let pillW = max(72, CGFloat(text.count) * 6.8 + 18)
            return hasWave ? (pillW + 28) : pillW
        }
        if hasWave {
            return 38
        }
        if !hasTrack && AppSettings.shared.showIdleAmbientWings {
            return 64
        }
        return 0
    }

    var collapsedWidth: CGFloat {
        if !hasPhysicalNotch {
            // Non-notched displays (MacBook Air M1, iMac, external displays):
            // Floating iPhone-style Dynamic Island pill with ambient info or compact track title!
            if MediaMonitor.shared.state.hasActiveTrack {
                let hasExam = ExamStore.shared.upcomingExams.first != nil
                return hasExam ? 316 : 264
            }
            return ExamStore.shared.upcomingExams.first != nil ? 200 : 164
        }

        let base = physicalNotchWidth
        let left = collapsedLeftWingWidth
        let right = collapsedRightWingWidth
        if left == 0 && right == 0 {
            return base
        }
        // Extend ONLY where space is available:
        // - Symmetrical when left wing is open (`left == right`)
        // - Strictly right-only (`left == 0`) when a long menu bar (e.g. Chrome's "Trợ giúp")
        //   reaches near the physical notch, guaranteeing 0px overlap on the left!
        return base + left + right
    }

    var collapsedCenterOffsetX: CGFloat {
        guard hasPhysicalNotch else { return 0 }
        return (collapsedRightWingWidth - collapsedLeftWingWidth) * 0.5
    }

    var hasTransientBanner: Bool {
        !isExpanded && (SystemHUDMonitor.shared.activeHUD != nil || ClipboardStore.shared.activeToast != nil)
    }

    var bannerWidth: CGFloat {
        if SystemHUDMonitor.shared.activeHUD != nil { return 344 }
        if ClipboardStore.shared.activeToast != nil { return 372 }
        return collapsedWidth
    }

    var bannerHeight: CGFloat {
        let topClearance = hasPhysicalNotch ? min(physicalNotchHeight, 32) : 14
        if SystemHUDMonitor.shared.activeHUD != nil { return topClearance + 46 }
        if ClipboardStore.shared.activeToast != nil { return topClearance + 56 }
        return collapsedHeight
    }

    var collapsedHeight: CGFloat {
        if hasPhysicalNotch {
            // Match the MacBook's REAL physical camera notch height (e.g. 37–38pt on Air M4)
            // so the bottom contour hugs 100% flush with zero step below the camera!
            return max(32, ceil(physicalNotchHeight))
        }
        return MediaMonitor.shared.state.hasActiveTrack ? 30 : 28
    }

    private init() {}
}

/// Strictly non-key panel by default so hovering/clicking NEVER steals keyboard focus from Safari, Orca, etc.
/// Only temporarily accepts key focus when the user explicitly clicks the Clipboard search input.
final class NonStealingNotchPanel: NSPanel {
    var allowKeyForTextInput: Bool = false
    override var canBecomeKey: Bool { allowKeyForTextInput }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// VSync-locked (`CADisplayLink`) spring physics GPU container for the Dynamic Island.
/// - Integrates true damped harmonic spring physics on every display refresh (60/120Hz) ONLY while moving
///   and pauses automatically (`0%` idle CPU) once settled!
/// - Smoothly interruptible mid-flight, zero CoreAnimation CGPath snapping bugs, zero SwiftUI re-layout!
final class NotchContainerNSView: NSView {
    var activeSizeProvider: (() -> (size: CGSize, centerOffsetX: CGFloat, topOffset: CGFloat, isExpanded: Bool, isBanner: Bool, hasPhysicalNotch: Bool))?
    var onFilesDropped: (([URL]) -> Void)?
    var onDropHoverChanged: ((Bool) -> Void)?

    private let shapeLayer = CAShapeLayer()
    private let ambientTintLayer = CAGradientLayer()
    private let ambientMaskLayer = CAShapeLayer()
    private let borderGradientLayer = CAGradientLayer()
    private let borderMaskLayer = CAShapeLayer()
    private let progressBorderLayer = CAShapeLayer()
    private let progressOuterGlowLayer = CAShapeLayer()
    private let contentMaskLayer = CAShapeLayer()
    private let glassMaskLayer = CAShapeLayer()
    private var liquidGlassView: NSView?
    private var currentProgressActive: Bool = false
    private var currentProgressFraction: CGFloat = 0
    private var curGlowAlpha: CGFloat = 0
    private var targetGlowAlpha: CGFloat = 0

    // VSync Spring Physics State
    private var displayLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var hasInitializedGeometry = false

    private var curW: CGFloat = 196
    private var velW: CGFloat = 0
    private var targetW: CGFloat = 196

    private var curH: CGFloat = 32
    private var velH: CGFloat = 0
    private var targetH: CGFloat = 32

    private var curTopR: CGFloat = 13
    private var velTopR: CGFloat = 0
    private var targetTopR: CGFloat = 13

    private var curBotR: CGFloat = 13
    private var velBotR: CGFloat = 0
    private var targetBotR: CGFloat = 13

    private var curDipDepth: CGFloat = 0
    private var velDipDepth: CGFloat = 0
    private var targetDipDepth: CGFloat = 0

    private var curTopOffset: CGFloat = 2
    private var velTopOffset: CGFloat = 0
    private var targetTopOffset: CGFloat = 2

    private var curCenterOffsetX: CGFloat = 0
    private var velCenterOffsetX: CGFloat = 0
    private var targetCenterOffsetX: CGFloat = 0

    private var curShadow: CGFloat = 0
    private var targetShadow: CGFloat = 0

    private var curExpandProgress: CGFloat = 0
    private var targetExpandProgress: CGFloat = 0

    private var currentPhysicalNotchWidth: CGFloat = 196
    private var currentHasPhysicalNotch: Bool = true
    private var isExpandingMotion: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        // 1. Crystal-clear macOS 26 Tahoe Liquid Glass (matching crisp transparent optical refraction)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frameRect)
            glass.autoresizingMask = [.width, .height]
            glass.style = .clear
            glass.cornerRadius = 26
            glass.tintColor = NSColor(red: 0.06, green: 0.06, blue: 0.09, alpha: 0.06)
            glass.wantsLayer = true
            glass.layer?.mask = glassMaskLayer
            glass.layer?.opacity = 0
            glass.isHidden = true
            addSubview(glass)
            self.liquidGlassView = glass
        } else {
            let blur = NSVisualEffectView(frame: frameRect)
            blur.autoresizingMask = [.width, .height]
            blur.material = .hudWindow
            blur.blendingMode = .behindWindow
            blur.state = .active
            blur.wantsLayer = true
            blur.layer?.mask = glassMaskLayer
            blur.layer?.opacity = 0
            blur.isHidden = true
            addSubview(blur)
            self.liquidGlassView = blur
        }

        // 2. Pure pitch-black layer when collapsed -> smoothly clears out to reveal Liquid Glass when expanded!
        shapeLayer.fillColor = NSColor.black.cgColor
        shapeLayer.shadowColor = NSColor.black.cgColor
        shapeLayer.shadowOffset = CGSize(width: 0, height: -10)
        shapeLayer.shadowRadius = 22
        shapeLayer.shadowOpacity = 0
        layer?.addSublayer(shapeLayer)

        // 3. Adaptive ambient light reflection inside the Liquid Glass
        ambientTintLayer.frame = frameRect
        ambientTintLayer.startPoint = CGPoint(x: 0.15, y: 1.0)
        ambientTintLayer.endPoint = CGPoint(x: 0.85, y: 0.0)
        ambientTintLayer.colors = [
            NSColor.white.withAlphaComponent(0.08).cgColor,
            NSColor.clear.cgColor
        ]
        ambientTintLayer.mask = ambientMaskLayer
        layer?.addSublayer(ambientTintLayer)

        // 4. Specular refractive rim border (bright top-left catchlight fading to subtle bottom-right edge)
        borderGradientLayer.frame = frameRect
        borderGradientLayer.startPoint = CGPoint(x: 0.0, y: 1.0)
        borderGradientLayer.endPoint = CGPoint(x: 1.0, y: 0.0)
        borderGradientLayer.colors = [
            NSColor.white.withAlphaComponent(0.36).cgColor,
            NSColor.white.withAlphaComponent(0.14).cgColor,
            NSColor.white.withAlphaComponent(0.08).cgColor
        ]
        borderMaskLayer.fillColor = NSColor.clear.cgColor
        borderMaskLayer.strokeColor = NSColor.white.cgColor
        borderMaskLayer.lineWidth = 1.0
        borderGradientLayer.mask = borderMaskLayer
        borderGradientLayer.zPosition = 100
        layer?.addSublayer(borderGradientLayer)

        // 5. Full glowing ambient rim driven directly by 120fps CADisplayLink (zero offscreen shadow blur lag!)
        progressOuterGlowLayer.fillColor = NSColor.clear.cgColor
        progressOuterGlowLayer.strokeColor = NSColor(red: 0.22, green: 0.88, blue: 0.50, alpha: 0.22).cgColor
        progressOuterGlowLayer.lineWidth = 4.2
        progressOuterGlowLayer.lineCap = .round
        progressOuterGlowLayer.opacity = 0
        progressOuterGlowLayer.zPosition = 104
        layer?.addSublayer(progressOuterGlowLayer)

        progressBorderLayer.fillColor = NSColor.clear.cgColor
        progressBorderLayer.strokeColor = NSColor(red: 0.22, green: 0.88, blue: 0.50, alpha: 0.72).cgColor
        progressBorderLayer.lineWidth = 1.35
        progressBorderLayer.lineCap = .round
        progressBorderLayer.strokeStart = 0
        progressBorderLayer.strokeEnd = 1.0
        progressBorderLayer.opacity = 0
        progressBorderLayer.zPosition = 105
        layer?.addSublayer(progressBorderLayer)

        registerForDraggedTypes([
            .fileURL,
            NSPasteboard.PasteboardType("NSFilenamesPboardType")
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func attachMaskedContent(_ view: NSView) {
        let maskWrapper = NSView(frame: bounds)
        maskWrapper.autoresizingMask = [.width, .height]
        maskWrapper.wantsLayer = true
        maskWrapper.layer?.backgroundColor = NSColor.clear.cgColor
        maskWrapper.layer?.mask = contentMaskLayer

        view.frame = maskWrapper.bounds
        view.autoresizingMask = [.width, .height]
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        maskWrapper.addSubview(view)

        addSubview(maskWrapper)
        borderGradientLayer.removeFromSuperlayer()
        layer?.addSublayer(borderGradientLayer)
        progressOuterGlowLayer.removeFromSuperlayer()
        layer?.addSublayer(progressOuterGlowLayer)
        progressBorderLayer.removeFromSuperlayer()
        layer?.addSublayer(progressBorderLayer)
    }

    func updateMediaGlowRim(isPlaying: Bool, color: NSColor) {
        currentProgressActive = isPlaying
        targetGlowAlpha = isPlaying ? 1.0 : 0.0
        let srgb = color.usingColorSpace(.sRGB) ?? NSColor.systemGreen
        let innerCG = srgb.withAlphaComponent(0.72).cgColor
        let outerCG = srgb.withAlphaComponent(0.20).cgColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progressBorderLayer.strokeColor = innerCG
        progressOuterGlowLayer.strokeColor = outerCG
        CATransaction.commit()

        ensureDisplayLink()
        lastFrameTimestamp = 0
        displayLink?.isPaused = false
    }

    func updateAmbientTint(color: NSColor?) {
        let accent = (color ?? NSColor.white).usingColorSpace(.sRGB) ?? NSColor.white
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.35)
        ambientTintLayer.colors = [
            accent.withAlphaComponent(0.14).cgColor,
            NSColor.white.withAlphaComponent(0.03).cgColor,
            NSColor.clear.cgColor
        ]
        CATransaction.commit()
    }

    var isAnimating: Bool {
        guard let link = displayLink else { return false }
        return !link.isPaused
    }

    private func ensureDisplayLink() {
        guard displayLink == nil else { return }
        let link = self.displayLink(target: self, selector: #selector(stepSpring(_:)))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func activeRect(paddingX: CGFloat = 0, paddingY: CGFloat = 0) -> CGRect {
        let w = curW + paddingX * 2
        let h = curH + paddingY
        let x = (bounds.width - w) / 2 + curCenterOffsetX
        let y = bounds.height - curTopOffset - h
        return CGRect(x: x, y: y, width: w, height: h)
    }

    func updateNotchLayer(animated: Bool, dropHighlighted: Bool = false) {
        guard let info = activeSizeProvider?() else { return }
        currentHasPhysicalNotch = info.hasPhysicalNotch
        currentPhysicalNotchWidth = NotchViewModel.shared.physicalNotchWidth
        isExpandingMotion = info.isExpanded

        targetW = info.size.width
        targetH = info.size.height
        targetCenterOffsetX = info.centerOffsetX
        // Flush at top edge (0px gap!) so the physical black camera notch merges 100% seamlessly
        // into the solid black island while bottom corners hug cleanly around the notch!
        targetTopOffset = info.hasPhysicalNotch ? 0 : 6
        targetTopR = info.isExpanded ? 18 : (info.isBanner ? 14 : (info.hasPhysicalNotch ? 4 : 15))
        targetBotR = info.isExpanded ? 26 : (info.isBanner ? 20 : (info.hasPhysicalNotch ? 13 : 15))
        targetDipDepth = 0
        targetShadow = info.isExpanded ? 0.36 : (info.isBanner ? 0.24 : (info.hasPhysicalNotch ? 0.0 : 0.22))
        // Banner stays sleek deep black like Notchy HUD/Toast; Expanded morphs into translucent Liquid Glass!
        targetExpandProgress = info.isExpanded ? 1.0 : 0.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderMaskLayer.lineWidth = dropHighlighted ? 1.6 : 1.15
        if dropHighlighted {
            borderGradientLayer.colors = [
                NSColor.controlAccentColor.withAlphaComponent(0.95).cgColor,
                NSColor.controlAccentColor.withAlphaComponent(0.65).cgColor
            ]
        } else {
            borderGradientLayer.colors = [
                NSColor.white.withAlphaComponent(0.58).cgColor,
                NSColor.white.withAlphaComponent(0.24).cgColor,
                NSColor.white.withAlphaComponent(0.12).cgColor
            ]
        }
        CATransaction.commit()

        if !animated || !hasInitializedGeometry {
            hasInitializedGeometry = true
            curW = targetW; velW = 0
            curH = targetH; velH = 0
            curTopR = targetTopR; velTopR = 0
            curBotR = targetBotR; velBotR = 0
            curDipDepth = targetDipDepth; velDipDepth = 0
            curTopOffset = targetTopOffset; velTopOffset = 0
            curCenterOffsetX = targetCenterOffsetX; velCenterOffsetX = 0
            curShadow = targetShadow
            curExpandProgress = targetExpandProgress
            displayLink?.isPaused = true
            applyCurrentGeometry()
            return
        }

        ensureDisplayLink()
        lastFrameTimestamp = 0
        displayLink?.isPaused = false
    }

    @objc private func stepSpring(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt: CGFloat
        if lastFrameTimestamp == 0 {
            dt = 1.0 / 60.0
        } else {
            dt = CGFloat(min(1.0 / 30.0, max(1.0 / 240.0, now - lastFrameTimestamp)))
        }
        lastFrameTimestamp = now

        let stiffness: CGFloat = isExpandingMotion ? 340 : 420
        let damping: CGFloat = isExpandingMotion ? 29.5 : 37.0

        stepScalar(value: &curW, velocity: &velW, target: targetW, stiffness: stiffness, damping: damping, dt: dt)
        stepScalar(value: &curH, velocity: &velH, target: targetH, stiffness: stiffness, damping: damping, dt: dt)
        stepScalar(value: &curTopR, velocity: &velTopR, target: targetTopR, stiffness: stiffness, damping: damping, dt: dt)
        stepScalar(value: &curBotR, velocity: &velBotR, target: targetBotR, stiffness: stiffness, damping: damping, dt: dt)
        stepScalar(value: &curDipDepth, velocity: &velDipDepth, target: targetDipDepth, stiffness: stiffness, damping: damping, dt: dt)
        stepScalar(value: &curTopOffset, velocity: &velTopOffset, target: targetTopOffset, stiffness: stiffness, damping: damping, dt: dt)
        stepScalar(value: &curCenterOffsetX, velocity: &velCenterOffsetX, target: targetCenterOffsetX, stiffness: stiffness, damping: damping, dt: dt)
        curShadow += (targetShadow - curShadow) * min(1.0, dt * 14.0)
        curExpandProgress += (targetExpandProgress - curExpandProgress) * min(1.0, dt * 15.0)
        // Smooth exponential 120fps fade for the glowing playback rim on Play/Pause
        curGlowAlpha += (targetGlowAlpha - curGlowAlpha) * (1.0 - exp(-dt * 6.8))

        let settled =
            abs(curW - targetW) < 0.25 && abs(velW) < 0.5 &&
            abs(curH - targetH) < 0.25 && abs(velH) < 0.5 &&
            abs(curTopR - targetTopR) < 0.1 &&
            abs(curBotR - targetBotR) < 0.1 &&
            abs(curDipDepth - targetDipDepth) < 0.1 &&
            abs(curTopOffset - targetTopOffset) < 0.1 &&
            abs(curCenterOffsetX - targetCenterOffsetX) < 0.15 && abs(velCenterOffsetX) < 0.4 &&
            abs(curExpandProgress - targetExpandProgress) < 0.01 &&
            abs(curGlowAlpha - targetGlowAlpha) < 0.005

        if settled {
            curW = targetW; velW = 0
            curH = targetH; velH = 0
            curTopR = targetTopR; velTopR = 0
            curBotR = targetBotR; velBotR = 0
            curDipDepth = targetDipDepth; velDipDepth = 0
            curTopOffset = targetTopOffset; velTopOffset = 0
            curCenterOffsetX = targetCenterOffsetX; velCenterOffsetX = 0
            curShadow = targetShadow
            curExpandProgress = targetExpandProgress
            curGlowAlpha = targetGlowAlpha
            link.isPaused = true
        }

        applyCurrentGeometry()
    }

    private func stepScalar(
        value: inout CGFloat,
        velocity: inout CGFloat,
        target: CGFloat,
        stiffness: CGFloat,
        damping: CGFloat,
        dt: CGFloat
    ) {
        // Semi-implicit Euler in 2 substeps for rock-solid numerical stability at any refresh rate
        let subDt = dt * 0.5
        for _ in 0..<2 {
            let accel = -stiffness * (value - target) - damping * velocity
            velocity += accel * subDt
            value += velocity * subDt
        }
    }

    private func applyCurrentGeometry() {
        let w = max(60, curW)
        let h = max(24, curH)
        let x = (bounds.width - w) / 2 + curCenterOffsetX
        let y = bounds.height - curTopOffset - h
        let rect = CGRect(x: x, y: y, width: w, height: h)

        let p = max(0, min(1, curExpandProgress))
        let isBannerVisible = activeSizeProvider?().isBanner ?? false
        let hasCollapsedWings = curW > (currentPhysicalNotchWidth + 6)
        let isCollapsedNotched = currentHasPhysicalNotch && p < 0.08 && !isBannerVisible

        // On collapsed notched MacBook, use Apple's authentic concave top-shoulder notch silhouette
        // (top-left & top-right smoothly curve outward into the top display bezel!)
        let path: CGPath
        if isCollapsedNotched {
            path = Self.makeAppleConcaveNotchPath(
                in: rect,
                topFlareRadius: 8.5,
                bottomCornerRadius: max(8, curBotR),
                closedTop: true
            )
        } else {
            path = Self.makeHuggingNotchPath(
                in: rect,
                topCornerRadius: max(6, curTopR),
                bottomCornerRadius: max(6, curBotR),
                notchCutoutWidth: currentPhysicalNotchWidth + 6,
                notchCutoutDepth: max(0, curDipDepth)
            )
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Collapsed (p=0): 100% pure pitch-black merging seamlessly with physical camera;
        // Expanded (p=1): Crystal-clear Liquid Glass (0.06 tint) with bright specular rim!
        let blackOverlayAlpha = 1.0 - p * 0.94 // 1.00 collapsed/banner -> 0.06 crystal-clear expanded
        shapeLayer.fillColor = NSColor(red: 0.0, green: 0.0, blue: 0.0, alpha: blackOverlayAlpha).cgColor
        if let glass = liquidGlassView {
            let shouldHide = p < 0.004
            if glass.isHidden != shouldHide {
                glass.isHidden = shouldHide
            }
            glass.layer?.opacity = Float(p)
        }

        ambientTintLayer.opacity = Float(p * 0.85)
        let collapsedRimOpacity: CGFloat = {
            if isBannerVisible { return 0.42 }
            if !currentHasPhysicalNotch { return 0.26 }
            // State 1 Idle Ambient Notch: whisper-thin 1px subtle dark glass contour along shoulders & bottom!
            return hasCollapsedWings ? 0.24 : 0.0
        }()
        borderGradientLayer.opacity = Float(max(p, collapsedRimOpacity))

        shapeLayer.path = path
        if curShadow > 0.01 {
            shapeLayer.shadowPath = path
            shapeLayer.shadowOpacity = Float(curShadow)
        } else if shapeLayer.shadowOpacity > 0 {
            shapeLayer.shadowOpacity = 0
        }
        ambientMaskLayer.path = path

        // On collapsed notched MacBook, trace ONLY the open-top concave-shoulder U contour
        // so the hairline glass rim & album glow hug the physical notch cleanly without cutting across the top bezel!
        let rimPath: CGPath
        if isCollapsedNotched {
            let insetRect = CGRect(
                x: rect.minX + 0.65,
                y: rect.minY + 0.65,
                width: max(20, rect.width - 1.3),
                height: max(12, rect.height - 0.65)
            )
            rimPath = Self.makeAppleConcaveNotchPath(
                in: insetRect,
                topFlareRadius: 8.5,
                bottomCornerRadius: max(7, curBotR - 0.5),
                closedTop: false
            )
            borderMaskLayer.path = rimPath
        } else {
            borderMaskLayer.path = path
            rimPath = Self.makeClockwiseTopCenterRoundedRect(
                in: rect.insetBy(dx: 0.8, dy: 0.8),
                topCornerRadius: max(6, curTopR),
                bottomCornerRadius: max(6, curBotR)
            )
        }

        // State 2 & 3 (Now Playing): warm album-accent glow rim appears smoothly on BOTH collapsed & expanded!
        let glowVisibility: CGFloat = {
            if isBannerVisible { return 0 }
            if !currentHasPhysicalNotch { return max(p, 0.62) }
            return max(p, hasCollapsedWings ? 0.72 : 0.0)
        }()
        let effectiveGlow = Float(curGlowAlpha * glowVisibility)
        progressBorderLayer.path = rimPath
        progressBorderLayer.opacity = effectiveGlow * 0.90
        progressOuterGlowLayer.path = rimPath
        progressOuterGlowLayer.opacity = effectiveGlow * 0.85
        contentMaskLayer.path = path
        glassMaskLayer.path = path
        CATransaction.commit()
    }

    /// Authentic Apple MacBook notch silhouette with smooth outward-flaring concave top shoulders
    /// merging flush (0px) into the top screen bezel and rounded bottom corners (`AppKit` bottom-left coords).
    private static func makeAppleConcaveNotchPath(
        in rect: CGRect,
        topFlareRadius: CGFloat,
        bottomCornerRadius: CGFloat,
        closedTop: Bool
    ) -> CGPath {
        let rTop = min(topFlareRadius, rect.height * 0.32)
        let rBot = min(bottomCornerRadius, rect.height - rTop - 1, rect.width * 0.25)
        let path = CGMutablePath()

        // Start at top-left concave shoulder tip flush against top bezel (y = rect.maxY)
        path.move(to: CGPoint(x: rect.minX - rTop, y: rect.maxY))
        // Concave top-left shoulder curving smoothly down into the left vertical wall
        path.addArc(
            tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
            tangent2End: CGPoint(x: rect.minX, y: rect.maxY - rTop),
            radius: rTop
        )
        // Left vertical edge down to bottom-left curve
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + rBot))
        // Convex bottom-left corner
        path.addArc(
            tangent1End: CGPoint(x: rect.minX, y: rect.minY),
            tangent2End: CGPoint(x: rect.minX + rBot, y: rect.minY),
            radius: rBot
        )
        // Bottom horizontal edge
        path.addLine(to: CGPoint(x: rect.maxX - rBot, y: rect.minY))
        // Convex bottom-right corner
        path.addArc(
            tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
            tangent2End: CGPoint(x: rect.maxX, y: rect.minY + rBot),
            radius: rBot
        )
        // Right vertical edge up to concave top-right shoulder
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - rTop))
        // Concave top-right shoulder curving smoothly outward into top bezel
        path.addArc(
            tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
            tangent2End: CGPoint(x: rect.maxX + rTop, y: rect.maxY),
            radius: rTop
        )
        path.addLine(to: CGPoint(x: rect.maxX + rTop, y: rect.maxY))

        if closedTop {
            path.closeSubpath()
        }
        return path
    }

    /// Clockwise rounded-rect path starting at 12 o'clock (top-center) so `strokeEnd` traces naturally
    /// around the Dynamic Island rim from 0% to 100%!
    private static func makeClockwiseTopCenterRoundedRect(
        in rect: CGRect,
        topCornerRadius: CGFloat,
        bottomCornerRadius: CGFloat
    ) -> CGPath {
        let r = min(bottomCornerRadius, rect.height * 0.48, rect.width * 0.25)
        let rt = min(topCornerRadius, rect.height * 0.48, rect.width * 0.25)
        let path = CGMutablePath()
        // Bottom-left AppKit coords: maxY is TOP, minY is BOTTOM
        path.move(to: CGPoint(x: rect.midX, y: rect.maxY))
        // Top-right corner
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.maxX, y: rect.minY), radius: rt)
        // Bottom-right corner
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.minX, y: rect.minY), radius: r)
        // Bottom-left corner
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY), radius: r)
        // Top-left corner
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.midX, y: rect.maxY), radius: rt)
        path.closeSubpath()
        return path
    }

    /// 4-corner smooth convex rounded card with a sleek curved U-shaped cutout along the top center
    /// that hugs right around the MacBook's physical camera notch (bottom-left AppKit coordinates).
    private static func makeHuggingNotchPath(
        in rect: CGRect,
        topCornerRadius: CGFloat,
        bottomCornerRadius: CGFloat,
        notchCutoutWidth: CGFloat,
        notchCutoutDepth: CGFloat
    ) -> CGPath {
        let rt = min(topCornerRadius, rect.height * 0.48, rect.width * 0.25)
        let rb = min(bottomCornerRadius, rect.height * 0.48, rect.width * 0.25)

        // If no cutout dip (non-notched display or narrow collapsed pill), use crisp continuous rounded rect
        let minWidthForDip = notchCutoutWidth + rt * 2 + 24
        guard notchCutoutDepth >= 2.0, rect.width > minWidthForDip else {
            return CGPath(roundedRect: rect, cornerWidth: rb, cornerHeight: rb, transform: nil)
        }

        let k: CGFloat = 0.58
        let dip = min(notchCutoutDepth, rect.height * 0.52)
        let dipR = min(9.5, dip * 0.46)
        let notchLeft = rect.midX - notchCutoutWidth / 2
        let notchRight = rect.midX + notchCutoutWidth / 2

        let path = CGMutablePath()

        // Start on left vertical edge just below top-left convex corner
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY - rt))

        // 1. Top-left convex corner
        path.addCurve(
            to: CGPoint(x: rect.minX + rt, y: rect.maxY),
            control1: CGPoint(x: rect.minX, y: rect.maxY - rt * (1 - k)),
            control2: CGPoint(x: rect.minX + rt * (1 - k), y: rect.maxY)
        )

        // 2. Top-left straight edge to U-cutout left shoulder
        path.addLine(to: CGPoint(x: notchLeft - dipR, y: rect.maxY))

        // 3. Left outer shoulder curving down into camera cutout
        path.addCurve(
            to: CGPoint(x: notchLeft, y: rect.maxY - dipR),
            control1: CGPoint(x: notchLeft - dipR * (1 - k), y: rect.maxY),
            control2: CGPoint(x: notchLeft, y: rect.maxY - dipR * (1 - k))
        )

        // 4. Left vertical wall of camera cutout
        path.addLine(to: CGPoint(x: notchLeft, y: rect.maxY - dip + dipR))

        // 5. Bottom-left inner corner of camera cutout
        path.addCurve(
            to: CGPoint(x: notchLeft + dipR, y: rect.maxY - dip),
            control1: CGPoint(x: notchLeft, y: rect.maxY - dip + dipR * (1 - k)),
            control2: CGPoint(x: notchLeft + dipR * (1 - k), y: rect.maxY - dip)
        )

        // 6. Bottom edge hugging directly under physical camera
        path.addLine(to: CGPoint(x: notchRight - dipR, y: rect.maxY - dip))

        // 7. Bottom-right inner corner of camera cutout
        path.addCurve(
            to: CGPoint(x: notchRight, y: rect.maxY - dip + dipR),
            control1: CGPoint(x: notchRight - dipR * (1 - k), y: rect.maxY - dip),
            control2: CGPoint(x: notchRight, y: rect.maxY - dip + dipR * (1 - k))
        )

        // 8. Right vertical wall of camera cutout
        path.addLine(to: CGPoint(x: notchRight, y: rect.maxY - dipR))

        // 9. Right outer shoulder curving back up to top edge
        path.addCurve(
            to: CGPoint(x: notchRight + dipR, y: rect.maxY),
            control1: CGPoint(x: notchRight, y: rect.maxY - dipR * (1 - k)),
            control2: CGPoint(x: notchRight + dipR * (1 - k), y: rect.maxY)
        )

        // 10. Top-right straight edge
        path.addLine(to: CGPoint(x: rect.maxX - rt, y: rect.maxY))

        // 11. Top-right convex corner
        path.addCurve(
            to: CGPoint(x: rect.maxX, y: rect.maxY - rt),
            control1: CGPoint(x: rect.maxX - rt * (1 - k), y: rect.maxY),
            control2: CGPoint(x: rect.maxX, y: rect.maxY - rt * (1 - k))
        )

        // 12. Right vertical edge
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + rb))

        // 13. Bottom-right convex corner
        path.addCurve(
            to: CGPoint(x: rect.maxX - rb, y: rect.minY),
            control1: CGPoint(x: rect.maxX, y: rect.minY + rb * (1 - k)),
            control2: CGPoint(x: rect.maxX - rb * (1 - k), y: rect.minY)
        )

        // 14. Bottom straight edge
        path.addLine(to: CGPoint(x: rect.minX + rb, y: rect.minY))

        // 15. Bottom-left convex corner
        path.addCurve(
            to: CGPoint(x: rect.minX, y: rect.minY + rb),
            control1: CGPoint(x: rect.minX + rb * (1 - k), y: rect.minY),
            control2: CGPoint(x: rect.minX, y: rect.minY + rb * (1 - k))
        )

        path.closeSubpath()
        return path
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard activeRect().contains(local) else { return nil }
        return super.hitTest(point)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = extractFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return [] }
        onDropHoverChanged?(true)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDropHoverChanged?(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDropHoverChanged?(false)
        let urls = extractFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        onFilesDropped?(urls)
        return true
    }

    private func extractFileURLs(from pb: NSPasteboard) -> [URL] {
        if let objs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !objs.isEmpty {
            return objs
        }
        if let paths = pb.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String] {
            return paths.map { URL(fileURLWithPath: $0) }
        }
        return []
    }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class NotchPanelController {
    static let shared = NotchPanelController()

    private var panel: NonStealingNotchPanel?
    private var containerView: NotchContainerNSView?
    private var hoverPollTimer: Timer?
    private var fullscreenPollTimer: Timer?
    private var enterHoverStart: CFAbsoluteTime?
    private var exitHoverStart: CFAbsoluteTime?
    private var observers: [NSObjectProtocol] = []

    let vm = NotchViewModel.shared

    private init() {}

    func start() {
        setupMainPanel()
        updateScreenMetricsAndFrame()
        setupHoverPoller()
        setupSystemObservers()
        setupFullscreenPoller()
        checkFullscreenStateAsync()
    }

    func showSettings() {
        SettingsWindowController.shared.show()
    }

    func toggleExpandedManually() {
        if vm.isExpanded {
            collapse(force: true)
        } else {
            expand()
        }
    }

    var isSpringAnimating: Bool {
        containerView?.isAnimating ?? false
    }

    func isPointerInsideExpandedNotch() -> Bool {
        guard vm.isExpanded, let panel, let container = containerView else { return false }
        let localRect = container.activeRect(paddingX: 10, paddingY: 10)
        let screenRect = panel.convertToScreen(localRect)
        return screenRect.contains(NSEvent.mouseLocation)
    }

    /// Returns true when number keys `1`–`5` should switch tabs inside the expanded Dynamic Island
    /// (works even when no music is playing, while never stealing digits from Clipboard search or apps below a pinned island!).
    func shouldHandleNotchTabShortcut() -> Bool {
        guard vm.isExpanded,
              !(panel?.allowKeyForTextInput ?? false),
              !QuickLookPreviewController.shared.isPreviewVisible else {
            return false
        }
        if vm.isPinned {
            return isPointerInsideExpandedNotch()
        }
        return true
    }

    func selectTabViaShortcut(_ tab: NotchTab) {
        let wasCameraOpen = vm.isCameraMirrorOpen
        if tab != .clipboard {
            releaseTextInputFocus()
        }
        withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
            vm.selectedTab = tab
            vm.isCameraMirrorOpen = false
        }
        if wasCameraOpen {
            CameraMirrorManager.shared.stop()
        }
        refreshNotchShape(animated: true)
    }

    /// Returns true when keyboard media shortcuts (`Space`, `←`, `→`) should control music while Dynamic Island is open,
    /// without interfering with Clipboard search typing, Quick Look file preview, or typing in apps behind a pinned island!
    func shouldHandleSpaceForMedia() -> Bool {
        guard vm.isExpanded,
              MediaMonitor.shared.state.hasActiveTrack,
              !(panel?.allowKeyForTextInput ?? false),
              !QuickLookPreviewController.shared.isPreviewVisible else {
            return false
        }

        // If hovering Drop Box with items, let Quick Look handle Space / arrows
        let mouse = NSEvent.mouseLocation
        if DropBoxPanelController.shared.state.isVisible,
           let dropFrame = DropBoxPanelController.shared.dropBoxWindow?.frame,
           dropFrame.contains(mouse) {
            return false
        }

        // If hovering a file card in Shelf tab (`Tệp`), let Quick Look handle Space / arrows
        if vm.selectedTab == .shelf && !ShelfStore.shared.items.isEmpty && ShelfStore.shared.hoveredItemID != nil {
            return false
        }

        // When pinned, only intercept keyboard shortcuts if pointer is actually over the Dynamic Island
        // so user can still type freely in Chrome/VSCode below a pinned island!
        if vm.isPinned {
            return isPointerInsideExpandedNotch()
        }

        return true
    }

    func refreshNotchShape(animated: Bool = true) {
        if !vm.isExpanded {
            // Allow clicking Clipboard Toast banner directly; keep Volume/Brightness HUD & collapsed pill click-through!
            panel?.ignoresMouseEvents = (ClipboardStore.shared.activeToast == nil)
        }
        containerView?.updateNotchLayer(animated: animated, dropHighlighted: vm.isDropTargeted)
    }

    func focusForTextInput() {
        guard let panel, vm.isExpanded else { return }
        panel.allowKeyForTextInput = true
        NSApp.activate()
        panel.makeKey()
    }

    func releaseTextInputFocus() {
        panel?.allowKeyForTextInput = false
    }

    func refreshAmbientTint(_ color: Color) {
        containerView?.updateAmbientTint(color: NSColor(color))
    }

    func refreshMediaGlowRim(isPlaying: Bool, color: Color) {
        containerView?.updateMediaGlowRim(isPlaying: isPlaying, color: NSColor(color))
    }

    private func setupMainPanel() {
        let rect = NSRect(x: 0, y: 0, width: vm.canvasWidth, height: vm.canvasHeight)
        let panel = NonStealingNotchPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.acceptsMouseMovedEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        // Start completely click-through when collapsed so NotchPanel NEVER blocks Drop Box or apps below!
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false

        let container = NotchContainerNSView(frame: rect)
        container.activeSizeProvider = { [weak self] in
            guard let self else { return (.zero, 0, 0, false, false, true) }
            let isExp = self.vm.isExpanded
            let isBanner = self.vm.hasTransientBanner
            let w: CGFloat
            let h: CGFloat
            let centerOffsetX: CGFloat
            if isExp {
                w = self.vm.expandedWidth
                h = self.vm.expandedHeight
                centerOffsetX = 0
            } else if isBanner {
                w = self.vm.bannerWidth
                h = self.vm.bannerHeight
                centerOffsetX = 0
            } else {
                w = self.vm.collapsedWidth
                h = self.vm.collapsedHeight
                centerOffsetX = self.vm.collapsedCenterOffsetX
            }
            let topOffset: CGFloat = self.vm.hasPhysicalNotch ? 0 : 6
            return (CGSize(width: w, height: h), centerOffsetX, topOffset, isExp, isBanner, self.vm.hasPhysicalNotch)
        }
        container.onDropHoverChanged = { [weak self] targeted in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.vm.isDropTargeted = targeted
                if targeted && !self.vm.isExpanded {
                    self.expand()
                }
                self.containerView?.updateNotchLayer(animated: false, dropHighlighted: targeted)
            }
        }
        container.onFilesDropped = { [weak self] urls in
            MainActor.assumeIsolated {
                guard let self else { return }
                let icsURLs = urls.filter { $0.pathExtension.lowercased() == "ics" }
                let otherURLs = urls.filter { $0.pathExtension.lowercased() != "ics" }
                if !icsURLs.isEmpty {
                    let prevExamCount = ExamStore.shared.exams.count
                    let prevClassCount = ExamStore.shared.classes.count
                    for u in icsURLs { _ = ExamStore.shared.importICS(from: u) }
                    if ExamStore.shared.classes.count > prevClassCount && ExamStore.shared.exams.count == prevExamCount {
                        self.vm.selectedTab = .tkb
                    } else {
                        self.vm.selectedTab = .exams
                    }
                }
                if !otherURLs.isEmpty {
                    ShelfStore.shared.addFiles(otherURLs)
                    if icsURLs.isEmpty { self.vm.selectedTab = .shelf }
                }
                self.refreshNotchShape(animated: true)
            }
        }

        let rootView = NotchRootView(
            vm: vm,
            media: MediaMonitor.shared,
            exams: ExamStore.shared,
            battery: BatteryMonitor.shared,
            shelf: ShelfStore.shared,
            hud: SystemHUDMonitor.shared,
            clipboard: ClipboardStore.shared,
            settings: AppSettings.shared,
            onOpenSettings: { [weak self] in self?.showSettings() },
            onShowDropBox: { DropBoxPanelController.shared.showNearTopRightOrLastPosition() },
            onOpenLockScreen: { LockScreenPanelController.shared.show() }
        )

        let hosting = FirstMouseHostingView(rootView: rootView)
        hosting.frame = rect
        hosting.autoresizingMask = [.width, .height]
        container.attachMaskedContent(hosting)

        panel.contentView = container
        panel.orderFrontRegardless()
        self.panel = panel
        self.containerView = container
    }

    func updateScreenMetricsAndFrame() {
        guard let screen = preferredNotchScreen(), let panel else { return }

        let safeTop = screen.safeAreaInsets.top
        if safeTop > 0 {
            vm.hasPhysicalNotch = true
            vm.physicalNotchHeight = safeTop
            if let leftRect = screen.auxiliaryTopLeftArea,
               let rightRect = screen.auxiliaryTopRightArea {
                let gap = screen.frame.width - leftRect.width - rightRect.width
                vm.physicalNotchWidth = max(160, min(260, gap))
            } else {
                vm.physicalNotchWidth = 196
            }
        } else {
            vm.hasPhysicalNotch = false
            vm.physicalNotchHeight = 30
            vm.physicalNotchWidth = 160
        }

        let originX = round(screen.frame.midX - vm.canvasWidth / 2)
        let originY = screen.frame.maxY - vm.canvasHeight
        panel.setFrame(NSRect(x: originX, y: originY, width: vm.canvasWidth, height: vm.canvasHeight), display: true)
        panel.orderFrontRegardless()
        containerView?.updateNotchLayer(animated: false, dropHighlighted: vm.isDropTargeted)
    }

    private func preferredNotchScreen() -> NSScreen? {
        if let notched = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) {
            return notched
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    /// 40Hz (25ms) direct WindowServer cursor check (`NSEvent.mouseLocation`).
    /// Works identically over the physical camera notch, Menu Bar, our own panel, and every other app ->
    /// ZERO blind spots, ZERO missed swipes across the top bar, ZERO flashing under the camera!
    private func setupHoverPoller() {
        let timer = Timer(timeInterval: 0.025, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluateCursor()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverPollTimer = timer
    }

    private func evaluateCursor() {
        guard let panel, !vm.isHiddenForFullscreen else { return }
        let mouse = NSEvent.mouseLocation
        let now = CFAbsoluteTimeGetCurrent()
        let topY = panel.frame.maxY
        let centerX = panel.frame.midX

        if vm.isExpanded {
            enterHoverStart = nil
            // Generous stay-open rect covering the entire expanded island + camera + margin
            let halfW = vm.expandedWidth / 2 + 24
            let minY = topY - (vm.expandedHeight + 22)
            let inside = abs(mouse.x - centerX) <= halfW && mouse.y >= minY && mouse.y <= topY + 4

            if inside || vm.isPinned || vm.isModalOpen || vm.isDropTargeted || CameraMirrorManager.shared.authState == .requesting || QuickLookPreviewController.shared.isPreviewVisible {
                exitHoverStart = nil
            } else {
                if exitHoverStart == nil {
                    exitHoverStart = now
                }
                let closeDelay = max(0.04, AppSettings.shared.hoverCloseDelayMs / 1000.0)
                if let start = exitHoverStart, (now - start) >= closeDelay {
                    exitHoverStart = nil
                    collapse(force: false)
                }
            }
        } else {
            exitHoverStart = nil
            // Generous top-notch trigger zone (works when swiping across the top bar too!)
            let halfW = max(vm.collapsedWidth, vm.physicalNotchWidth + 32) / 2
            let minY = topY - (vm.collapsedHeight + 6)
            let inside = abs(mouse.x - centerX) <= halfW && mouse.y >= minY && mouse.y <= topY + 4

            if inside {
                let openDelay = max(0.0, AppSettings.shared.hoverOpenDelayMs / 1000.0)
                if openDelay <= 0.01 {
                    expand()
                } else {
                    if enterHoverStart == nil {
                        enterHoverStart = now
                    }
                    if let start = enterHoverStart, (now - start) >= openDelay {
                        enterHoverStart = nil
                        expand()
                    }
                }
            } else {
                enterHoverStart = nil
            }
        }
    }

    func expand() {
        enterHoverStart = nil
        exitHoverStart = nil
        guard !vm.isHiddenForFullscreen, !LockScreenPanelController.shared.isVisible else { return }
        guard !vm.isExpanded else { return }

        SystemHUDMonitor.shared.activeHUD = nil
        ClipboardStore.shared.activeToast = nil
        vm.isExpanded = true
        panel?.ignoresMouseEvents = false
        containerView?.updateNotchLayer(animated: true, dropHighlighted: vm.isDropTargeted)

        // Defer non-urgent IOKit & AppleScript refreshes until AFTER the 60/120Hz expand spring lands
        // so frame #1–#20 have zero main-thread contention!
        Task {
            try? await Task.sleep(for: .milliseconds(360))
            guard self.vm.isExpanded else { return }
            BatteryMonitor.shared.refresh()
            await MediaMonitor.shared.refreshAll(force: false)
        }
    }

    func collapse(force: Bool) {
        enterHoverStart = nil
        exitHoverStart = nil
        if !force && (vm.isPinned || vm.isModalOpen || vm.isDropTargeted || CameraMirrorManager.shared.authState == .requesting || QuickLookPreviewController.shared.isPreviewVisible) { return }
        if vm.isCameraMirrorOpen {
            vm.isCameraMirrorOpen = false
            CameraMirrorManager.shared.stop()
        }
        panel?.allowKeyForTextInput = false
        guard vm.isExpanded else { return }

        vm.isExpanded = false
        panel?.ignoresMouseEvents = (ClipboardStore.shared.activeToast == nil)
        containerView?.updateNotchLayer(animated: true, dropHighlighted: false)
    }

    private func setupFullscreenPoller() {
        let timer = Timer(timeInterval: 0.85, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkFullscreenStateAsync()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fullscreenPollTimer = timer
    }

    private func setupSystemObservers() {
        let nc = NotificationCenter.default
        let wnc = NSWorkspace.shared.notificationCenter

        observers.append(
            nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.updateScreenMetricsAndFrame()
                    self?.checkFullscreenStateAsync()
                }
            }
        )

        observers.append(
            wnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(300))
                    self?.updateScreenMetricsAndFrame()
                    self?.checkFullscreenStateAsync()
                }
            }
        )

        observers.append(
            wnc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.checkFullscreenStateAsync()
                    try? await Task.sleep(for: .milliseconds(450))
                    self?.checkFullscreenStateAsync()
                }
            }
        )

        observers.append(
            wnc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.checkFullscreenStateAsync()
                    try? await Task.sleep(for: .milliseconds(350))
                    self?.checkFullscreenStateAsync()
                }
            }
        )
    }

    private func checkFullscreenStateAsync() {
        guard AppSettings.shared.hideInFullscreen else {
            if vm.isHiddenForFullscreen {
                vm.isHiddenForFullscreen = false
                panel?.alphaValue = 1
                panel?.orderFrontRegardless()
            }
            return
        }
        guard let screen = preferredNotchScreen() else { return }
        let screenSize = screen.frame.size
        let safeTop = screen.safeAreaInsets.top
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let screenOriginX = screen.frame.origin.x
        let screenOriginYFromTop = primaryHeight - screen.frame.maxY
        let finderRunning = NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "com.apple.finder" }
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0

        Task.detached(priority: .utility) {
            let isFull = Self.detectFullscreenOnScreen(
                screenOriginX: screenOriginX,
                screenOriginYFromTop: screenOriginYFromTop,
                screenSize: screenSize,
                safeTop: safeTop,
                finderRunning: finderRunning,
                frontmostPID: frontmostPID
            )
            await MainActor.run {
                let ctrl = NotchPanelController.shared
                if isFull != ctrl.vm.isHiddenForFullscreen {
                    ctrl.vm.isHiddenForFullscreen = isFull
                    if isFull {
                        ctrl.collapse(force: true)
                        ctrl.panel?.ignoresMouseEvents = true
                        ctrl.panel?.alphaValue = 0
                    } else {
                        ctrl.panel?.alphaValue = 1
                        ctrl.panel?.orderFrontRegardless()
                    }
                }
            }
        }
    }

    private nonisolated static func detectFullscreenOnScreen(
        screenOriginX: CGFloat,
        screenOriginYFromTop: CGFloat,
        screenSize: CGSize,
        safeTop: CGFloat,
        finderRunning: Bool,
        frontmostPID: pid_t
    ) -> Bool {
        // Signal 1: Direct Accessibility AXFullScreen check on frontmost app's focused window
        if AXIsProcessTrusted() && frontmostPID > 0 {
            let appEl = AXUIElementCreateApplication(frontmostPID)
            var focusedWin: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &focusedWin) == .success,
               let winRef = focusedWin {
                var fsValue: CFTypeRef?
                if AXUIElementCopyAttributeValue(winRef as! AXUIElement, "AXFullScreen" as CFString, &fsValue) == .success,
                   let isAXFull = fsValue as? Bool, isAXFull {
                    return true
                }
            }
        }

        // Signals 2, 3, 4: Inspect live WindowServer window list on this display
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }

        var hasMenubarOnScreen = false
        var hasFinderDesktopOnScreen = false
        var hasFullPanelAppWindow = false
        var hasNotchSafeFullAppWindow = false

        let screenRect = CGRect(x: screenOriginX, y: screenOriginYFromTop, width: screenSize.width, height: screenSize.height)
        let excludedOwners: Set<String> = [
            "Window Server", "Dock", "Finder", "Luma", "NotchIsland",
            "ControlCenter", "Trung tâm điều khiển", "NotificationCenter", "Trung tâm thông báo",
            "Wallpaper", "Spotlight"
        ]

        for info in infoList {
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            let name = info[kCGWindowName as String] as? String ?? ""
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            guard alpha > 0.01,
                  let b = info[kCGWindowBounds as String] as? [String: CGFloat] else { continue }

            let rx = b["X"] ?? 0
            let ry = b["Y"] ?? 0
            let rw = b["Width"] ?? 0
            let rh = b["Height"] ?? 0
            let winRect = CGRect(x: rx, y: ry, width: rw, height: rh)

            guard winRect.intersects(screenRect) else { continue }

            // Desktop Menubar window (layer 24)
            if owner == "Window Server" && layer == 24 && name == "Menubar" && rw >= screenSize.width - 10 && rh >= 18 && abs(ry - screenOriginYFromTop) <= 4 {
                hasMenubarOnScreen = true
                continue
            }

            // Finder Desktop canvas window (only exists on Desktop Spaces, never on dedicated macOS Fullscreen Spaces)
            if owner == "Finder" && layer < -1000 && rw >= screenSize.width - 10 && rh >= screenSize.height - 10 {
                hasFinderDesktopOnScreen = true
                continue
            }

            guard !excludedOwners.contains(owner) else { continue }
            guard layer >= 0 && layer < 24 else { continue }

            // Signal 2: Window covers full panel from top edge y==0 (Chrome/Safari video fullscreen, fullscreen games)
            if rw >= screenSize.width - 6 && rh >= screenSize.height - 6 && abs(ry - screenOriginYFromTop) <= 4 {
                hasFullPanelAppWindow = true
                break
            }

            // Notch-safe fullscreen candidate (fills full width & full height below notch/safeTop)
            let notchSafeMinH = screenSize.height - max(safeTop, 24) - 8
            if rw >= screenSize.width - 6 && rh >= notchSafeMinH {
                hasNotchSafeFullAppWindow = true
            }
        }

        if hasFullPanelAppWindow {
            return true
        }
        // Signal 3: Menu bar hidden while a full-size app covers the screen -> fullscreen!
        if !hasMenubarOnScreen && hasNotchSafeFullAppWindow {
            return true
        }
        // Signal 4: Dedicated macOS Fullscreen Space (no Finder desktop) + full-size app window -> fullscreen even if user pushes cursor up to reveal menu bar!
        if finderRunning && !hasFinderDesktopOnScreen && hasNotchSafeFullAppWindow {
            return true
        }
        return false
    }
}
