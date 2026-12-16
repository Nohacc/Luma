import AppKit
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

    let canvasWidth: CGFloat = 620
    let canvasHeight: CGFloat = 320

    var expandedWidth: CGFloat { 564 }

    var expandedHeight: CGFloat {
        let topClearance = hasPhysicalNotch ? min(physicalNotchHeight, 32) : 14
        return topClearance + 228
    }

    var collapsedLeftWingWidth: CGFloat {
        guard MediaMonitor.shared.state.hasActiveTrack else { return 0 }
        return MenuBarOverlapDetector.shared.leftWingMode.width
    }

    var collapsedRightWingWidth: CGFloat {
        if let exam = ExamStore.shared.upcomingExams.first {
            let text = exam.compactPillText()
            return max(74, CGFloat(text.count) * 6.8 + 20)
        }
        return 0
    }

    var collapsedWidth: CGFloat {
        let base = hasPhysicalNotch ? physicalNotchWidth : 156
        let left = collapsedLeftWingWidth
        let right = collapsedRightWingWidth
        // Keep the collapsed pill symmetrical around the physical notch ONLY by as much as each side needs,
        // so when left wing shrinks to 0 (e.g. on Chrome), the left edge hugs the physical notch tightly!
        let maxWing = max(left, right)
        let symmetryPad: CGFloat = maxWing > 0 ? 12 : 0
        if left == 0 && right == 0 {
            return base
        }
        // Only expand width symmetrically when left is allowed; if left is hidden due to menu overlap, stay tight!
        if left == 0 && right > 0 {
            return base + right * 2
        }
        return base + left + right + symmetryPad
    }

    var collapsedHeight: CGFloat {
        hasPhysicalNotch ? min(physicalNotchHeight, 32) : 30
    }

    private init() {}
}

/// Strictly non-key panel that NEVER gets clamped below the menu bar by AppKit
/// and NEVER steals keyboard focus from Safari, Orca, VS Code, or any active app.
final class NonStealingNotchPanel: NSPanel {
    override var canBecomeKey: Bool { false }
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
    var activeSizeProvider: (() -> (size: CGSize, topOffset: CGFloat, isExpanded: Bool, hasPhysicalNotch: Bool))?
    var onFilesDropped: (([URL]) -> Void)?
    var onDropHoverChanged: ((Bool) -> Void)?

    private let shapeLayer = CAShapeLayer()
    private let ambientTintLayer = CAGradientLayer()
    private let ambientMaskLayer = CAShapeLayer()
    private let borderGradientLayer = CAGradientLayer()
    private let borderMaskLayer = CAShapeLayer()
    private let contentMaskLayer = CAShapeLayer()
    private let glassMaskLayer = CAShapeLayer()
    private var liquidGlassView: NSView?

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
            glass.alphaValue = 0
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
            blur.alphaValue = 0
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
        let x = (bounds.width - w) / 2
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
        // Flush at top edge (0px gap!) so the physical black camera notch merges 100% seamlessly
        // into the solid black island while all 4 outer corners stay cleanly rounded!
        targetTopOffset = info.hasPhysicalNotch ? 0 : 6
        targetTopR = info.isExpanded ? 18 : 11
        targetBotR = info.isExpanded ? 26 : 14
        targetDipDepth = 0
        targetShadow = info.isExpanded ? 0.36 : 0.0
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

        let stiffness: CGFloat = isExpandingMotion ? 310 : 380
        let damping: CGFloat = isExpandingMotion ? 26.5 : 35.0

        stepScalar(value: &curW, velocity: &velW, target: targetW, stiffness: stiffness, damping: damping, dt: dt)
        stepScalar(value: &curH, velocity: &velH, target: targetH, stiffness: stiffness, damping: damping, dt: dt)
        stepScalar(value: &curTopR, velocity: &velTopR, target: targetTopR, stiffness: stiffness, damping: damping, dt: dt)
        stepScalar(value: &curBotR, velocity: &velBotR, target: targetBotR, stiffness: stiffness, damping: damping, dt: dt)
        stepScalar(value: &curDipDepth, velocity: &velDipDepth, target: targetDipDepth, stiffness: stiffness, damping: damping, dt: dt)
        stepScalar(value: &curTopOffset, velocity: &velTopOffset, target: targetTopOffset, stiffness: stiffness, damping: damping, dt: dt)
        curShadow += (targetShadow - curShadow) * min(1.0, dt * 14.0)
        curExpandProgress += (targetExpandProgress - curExpandProgress) * min(1.0, dt * 15.0)

        let settled =
            abs(curW - targetW) < 0.25 && abs(velW) < 0.5 &&
            abs(curH - targetH) < 0.25 && abs(velH) < 0.5 &&
            abs(curTopR - targetTopR) < 0.1 &&
            abs(curBotR - targetBotR) < 0.1 &&
            abs(curDipDepth - targetDipDepth) < 0.1 &&
            abs(curTopOffset - targetTopOffset) < 0.1 &&
            abs(curExpandProgress - targetExpandProgress) < 0.01

        if settled {
            curW = targetW; velW = 0
            curH = targetH; velH = 0
            curTopR = targetTopR; velTopR = 0
            curBotR = targetBotR; velBotR = 0
            curDipDepth = targetDipDepth; velDipDepth = 0
            curTopOffset = targetTopOffset; velTopOffset = 0
            curShadow = targetShadow
            curExpandProgress = targetExpandProgress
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
        let x = (bounds.width - w) / 2
        let y = bounds.height - curTopOffset - h
        let rect = CGRect(x: x, y: y, width: w, height: h)

        let path = Self.makeHuggingNotchPath(
            in: rect,
            topCornerRadius: max(6, curTopR),
            bottomCornerRadius: max(6, curBotR),
            notchCutoutWidth: currentPhysicalNotchWidth + 6,
            notchCutoutDepth: max(0, curDipDepth)
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Collapsed (p=0): 100% pure pitch-black merging seamlessly with physical camera;
        // Expanded (p=1): Crystal-clear Liquid Glass (0.06 tint) with bright specular rim!
        let p = max(0, min(1, curExpandProgress))
        let blackOverlayAlpha = 1.0 - p * 0.94 // 1.00 collapsed -> 0.06 crystal-clear expanded
        shapeLayer.fillColor = NSColor(red: 0.0, green: 0.0, blue: 0.0, alpha: blackOverlayAlpha).cgColor
        liquidGlassView?.alphaValue = p
        ambientTintLayer.opacity = Float(p * 0.85)
        borderGradientLayer.opacity = Float(p)

        shapeLayer.path = path
        shapeLayer.shadowPath = path
        shapeLayer.shadowOpacity = Float(curShadow)
        ambientMaskLayer.path = path
        borderMaskLayer.path = path
        contentMaskLayer.path = path
        glassMaskLayer.path = path
        CATransaction.commit()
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

    func refreshNotchShape(animated: Bool = true) {
        containerView?.updateNotchLayer(animated: animated, dropHighlighted: vm.isDropTargeted)
    }

    func refreshAmbientTint(_ color: Color) {
        containerView?.updateAmbientTint(color: NSColor(color))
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
            guard let self else { return (.zero, 0, false, true) }
            let w = self.vm.isExpanded ? self.vm.expandedWidth : self.vm.collapsedWidth
            let h = self.vm.isExpanded ? self.vm.expandedHeight : self.vm.collapsedHeight
            let topOffset: CGFloat = self.vm.hasPhysicalNotch ? 0 : 6
            return (CGSize(width: w, height: h), topOffset, self.vm.isExpanded, self.vm.hasPhysicalNotch)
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
            settings: AppSettings.shared,
            onOpenSettings: { [weak self] in self?.showSettings() },
            onShowDropBox: { DropBoxPanelController.shared.showNearTopRightOrLastPosition() }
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

            if inside || vm.isPinned || vm.isModalOpen || vm.isDropTargeted {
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
        guard !vm.isExpanded else { return }

        BatteryMonitor.shared.refresh()
        vm.isExpanded = true
        panel?.ignoresMouseEvents = false
        containerView?.updateNotchLayer(animated: true, dropHighlighted: vm.isDropTargeted)
        Task { await MediaMonitor.shared.refreshAll(force: false) }
    }

    func collapse(force: Bool) {
        enterHoverStart = nil
        exitHoverStart = nil
        if !force && (vm.isPinned || vm.isModalOpen || vm.isDropTargeted) { return }
        guard vm.isExpanded else { return }

        vm.isExpanded = false
        panel?.ignoresMouseEvents = true
        containerView?.updateNotchLayer(animated: true, dropHighlighted: false)
    }

    private func setupSystemObservers() {
        let nc = NotificationCenter.default
        let wnc = NSWorkspace.shared.notificationCenter

        observers.append(
            nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.updateScreenMetricsAndFrame()
                }
            }
        )

        observers.append(
            wnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(300))
                    self?.updateScreenMetricsAndFrame()
                }
            }
        )

        observers.append(
            wnc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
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
            }
            return
        }
        guard let screen = preferredNotchScreen() else { return }
        let screenSize = screen.frame.size

        Task.detached(priority: .utility) {
            var isFull = false
            if let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
                for info in infoList {
                    let layer = info[kCGWindowLayer as String] as? Int ?? 0
                    guard layer == 0 else { continue }
                    let owner = info[kCGWindowOwnerName as String] as? String ?? ""
                    if owner == "Window Server" || owner == "Dock" || owner == "Finder" || owner == "Luma" || owner == "NotchIsland" { continue }
                    if let boundsDict = info[kCGWindowBounds as String] as? [String: CGFloat] {
                        let w = boundsDict["Width"] ?? 0
                        let h = boundsDict["Height"] ?? 0
                        if abs(w - screenSize.width) < 4 && abs(h - screenSize.height) < 4 {
                            isFull = true
                            break
                        }
                    }
                }
            }
            await MainActor.run {
                let ctrl = NotchPanelController.shared
                if isFull != ctrl.vm.isHiddenForFullscreen {
                    ctrl.vm.isHiddenForFullscreen = isFull
                    if isFull {
                        ctrl.collapse(force: true)
                        ctrl.panel?.alphaValue = 0
                    } else {
                        ctrl.panel?.alphaValue = 1
                        ctrl.panel?.orderFrontRegardless()
                    }
                }
            }
        }
    }
}
