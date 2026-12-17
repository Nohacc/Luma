import AppKit
@preconcurrency import AVFoundation
import CoreImage
import SwiftUI

struct LockScreenView: View {
    var controller: LockScreenPanelController
    var media: MediaMonitor
    var lyrics: LyricsService
    var battery: BatteryMonitor
    @Bindable var settings: AppSettings
    var exams: ExamStore
    var onUnlock: () -> Void
    var onSleepDisplay: () -> Void

    @State private var isHoveringControls = false
    @Namespace private var lockTabNS

    /// When no music is active, Lock Screen always stays strictly in Mode 1 (`Gọn`),
    /// matching macOS's native Lock Screen cleanly until music starts playing!
    private var effectiveStyle: LockScreenStyle {
        media.state.hasActiveTrack ? settings.lockScreenStyle : .widget
    }

    init(
        controller: LockScreenPanelController,
        media: MediaMonitor,
        lyrics: LyricsService,
        battery: BatteryMonitor,
        exams: ExamStore,
        settings: AppSettings,
        onUnlock: @escaping () -> Void,
        onSleepDisplay: @escaping () -> Void
    ) {
        self.controller = controller
        self.media = media
        self.lyrics = lyrics
        self.battery = battery
        self.exams = exams
        self.settings = settings
        self.onUnlock = onUnlock
        self.onSleepDisplay = onSleepDisplay
    }

    var body: some View {
        GeometryReader { geo in
            let screenSize = geo.size
            ZStack {
                // Isolated Equatable GPU backdrop synced with macOS Lock Screen Aerial/Wallpaper
                LockScreenBackdropView(
                    style: effectiveStyle,
                    artworkImage: media.artworkImage,
                    artworkURL: media.state.artworkURL,
                    accentColor: media.artworkAccentColor,
                    wallpaperImage: controller.wallpaperImage,
                    aerialVideoURL: controller.aerialVideoURL,
                    isLockScreenVisible: controller.isVisible,
                    size: screenSize
                )
                .equatable()

                // Keep all 3 modes persistently mounted at 1.0 scale (NEVER scale NSGlassEffectView -> avoids
                // Tahoe WindowServer glass texture rebuilds!). Pure GPU opacity crossfade -> instant 120fps switch!
                ZStack {
                    widgetLockLayout(
                        screenSize: screenSize,
                        isActive: controller.isVisible && effectiveStyle == .widget
                    )
                    .opacity(effectiveStyle == .widget ? 1 : 0)
                    .allowsHitTesting(effectiveStyle == .widget)

                    lyricsLockLayout(
                        screenSize: screenSize,
                        isActive: controller.isVisible && effectiveStyle == .lyrics
                    )
                    .opacity(effectiveStyle == .lyrics ? 1 : 0)
                    .allowsHitTesting(effectiveStyle == .lyrics)

                    artworkLockLayout(
                        screenSize: screenSize,
                        isActive: controller.isVisible && effectiveStyle == .artwork
                    )
                    .opacity(effectiveStyle == .artwork ? 1 : 0)
                    .allowsHitTesting(effectiveStyle == .artwork)
                }
                .animation(.easeOut(duration: 0.20), value: effectiveStyle)
                .opacity(controller.isPresented ? 1 : 0)
                .offset(y: controller.isPresented ? 0 : 18)
                .animation(
                    controller.isPresented
                        ? .timingCurve(0.16, 1.0, 0.30, 1.0, duration: 0.44)
                        : .easeOut(duration: 0.22),
                    value: controller.isPresented
                )
                .frame(width: screenSize.width, height: screenSize.height)

                // Always-visible Liquid Glass bottom control dock pinned strictly to bottom
                VStack {
                    if let activeHUD = SystemHUDMonitor.shared.activeHUD {
                        NotchHUDBannerView(hud: activeHUD)
                            .frame(width: 276, height: 38)
                            .background(TahoeLiquidGlassSurface(cornerRadius: 999).equatable())
                            .overlay(Capsule().stroke(Color.white.opacity(0.34), lineWidth: 0.75))
                            .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
                            .padding(.top, 40)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                            .allowsHitTesting(false)
                    }
                    Spacer()
                    let showDock = controller.isPresented && !controller.isDockHidden
                    bottomControlDock
                        .padding(.bottom, 26)
                        .opacity(showDock ? 1 : 0)
                        .offset(y: showDock ? 0 : 28)
                        .allowsHitTesting(showDock)
                        .animation(
                            showDock
                                ? .timingCurve(0.16, 1.0, 0.30, 1.0, duration: 0.42)
                                : .easeOut(duration: 0.22),
                            value: showDock
                        )
                        .help("Nhấn ⌘H để ẩn/hiện thanh điều khiển")
                }
                .animation(.spring(response: 0.24, dampingFraction: 0.86), value: SystemHUDMonitor.shared.activeHUD != nil)
                .frame(width: screenSize.width, height: screenSize.height)
            }
            .frame(width: screenSize.width, height: screenSize.height)
            .clipped()
        }
        .ignoresSafeArea()
        .onChange(of: media.state.title) { _, _ in
            if media.state.hasActiveTrack {
                lyrics.ensureLyrics(title: media.state.title, artist: media.state.subtitle, duration: media.state.duration)
            }
        }
        .onAppear {
            if media.state.hasActiveTrack {
                lyrics.ensureLyrics(title: media.state.title, artist: media.state.subtitle, duration: media.state.duration)
            }
        }
    }

    // MARK: - Mode 1: Centered Liquid Glass Widget Lock Screen

    private func widgetLockLayout(screenSize: CGSize, isActive: Bool) -> some View {
        VStack(spacing: 0) {
            Spacer().frame(height: max(56, screenSize.height * 0.08))

            LockScreenClockHeader(dateSize: 22, clockSize: 108)
            statusStrip
                .padding(.top, 8)

            // Balanced spacers place the translucent Liquid Glass music card right at the optical center!
            Spacer()

            if media.state.hasActiveTrack {
                compactGlassPlayerWidget(isActive: isActive)
                    .frame(width: 396)
            } else if let upcoming = exams.upcomingExams.first {
                upcomingExamBanner(upcoming)
            }

            Spacer()
            Spacer().frame(height: 64)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Mode 2: 120fps Spotify-Style Lyrics Lock Screen

    private func lyricsLockLayout(screenSize: CGSize, isActive: Bool) -> some View {
        let contentH = max(320, min(460, screenSize.height - 260))
        let coverSize = min(276, max(210, contentH * 0.62))

        return VStack(spacing: 18) {
            LockScreenClockHeader(dateSize: 15, clockSize: 58)
                .padding(.top, 42)

            HStack(alignment: .center, spacing: 52) {
                // Left: Album cover + translucent Liquid Glass playback card
                VStack(spacing: 16) {
                    largeAlbumArt(size: coverSize, cornerRadius: 20)

                    if media.state.hasActiveTrack {
                        compactGlassPlayerWidget(isActive: isActive)
                            .frame(width: coverSize)
                    } else {
                        Text("Chưa có nhạc đang phát")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }

                // Right: Native 120fps CALayer Apple Music Sing word-by-word lyrics!
                LockScreenLyricsPanel(
                    media: media,
                    lyrics: lyrics,
                    hasActiveTrack: media.state.hasActiveTrack,
                    trackTitle: media.state.title,
                    lines: lyrics.lines,
                    isSynced: lyrics.isSynced,
                    isLoading: lyrics.isLoading,
                    isActive: isActive,
                    onSeekToSeconds: { sec in
                        if media.state.duration > 0 {
                            media.seek(to: sec / media.state.duration)
                        }
                    }
                )
                .frame(width: min(490, screenSize.width * 0.43), height: contentH)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, 76)
        }
        .padding(.horizontal, 48)
    }

    // MARK: - Mode 3: Full Artwork Showcase Lock Screen (Optically Centered!)

    private func artworkLockLayout(screenSize: CGSize, isActive: Bool) -> some View {
        let coverSize = min(306, max(224, screenSize.height * 0.34))

        return VStack(spacing: 0) {
            LockScreenClockHeader(dateSize: 17, clockSize: 72)
                .padding(.top, 44)

            Spacer()

            VStack(spacing: 20) {
                largeAlbumArt(size: coverSize, cornerRadius: 22)

                if media.state.hasActiveTrack {
                    VStack(spacing: 10) {
                        VStack(spacing: 3) {
                            Text(media.state.title)
                                .font(.system(size: 20, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(media.state.subtitle)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white.opacity(0.76))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: 380)

                        playbackProgressAndButtons(width: 310, isActive: isActive)
                    }
                } else {
                    statusStrip
                }
            }

            Spacer()
            Spacer().frame(height: 68)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Shared Crystal-Clear Liquid Glass Components

    private var statusStrip: some View {
        HStack(spacing: 14) {
            HStack(spacing: 5) {
                Image(systemName: battery.isCharging ? "bolt.fill" : "battery.75")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(battery.isCharging ? Color.green : .white.opacity(0.92))
                Text("\(battery.percentage)%")
                    .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.94))
            }

            if let exam = exams.upcomingExams.first {
                HStack(spacing: 5) {
                    Image(systemName: "graduationcap.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(exam.urgency().accentColor)
                    Text("\(exam.courseCode) · \(exam.countdownText())")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                }
            } else if let glance = exams.nextClassGlance {
                HStack(spacing: 5) {
                    Image(systemName: "calendar")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.cyan)
                    Text("\(glance.dayLabel) · \(glance.session.courseCode) (\(glance.session.timeRangeString))")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                }
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 6.5)
        .background(TahoeLiquidGlassSurface(cornerRadius: 999).equatable())
        .overlay(Capsule().stroke(Color.white.opacity(0.32), lineWidth: 0.7))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    private func compactGlassPlayerWidget(isActive: Bool) -> some View {
        VStack(spacing: 11) {
            HStack(spacing: 12) {
                if let art = media.artworkImage {
                    Image(nsImage: art)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 46, height: 46)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.white.opacity(0.24), lineWidth: 0.6)
                        )
                } else {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.14))
                        .frame(width: 46, height: 46)
                        .overlay(Image(systemName: "music.note").foregroundStyle(.white.opacity(0.75)))
                }

                VStack(alignment: .leading, spacing: 2.5) {
                    Text(media.state.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(media.state.subtitle)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.76))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                AudioWaveformView(
                    isPlaying: isActive && media.state.isPlaying,
                    barCount: 5,
                    maxHeight: 16,
                    barWidth: 2.2,
                    spacing: 2.2,
                    accentColor: media.artworkAccentColor
                )
            }

            playbackProgressAndButtons(width: nil, isActive: isActive)
        }
        .padding(16)
        .background(TahoeLiquidGlassSurface(cornerRadius: 22).equatable())
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.48), Color.white.opacity(0.14), Color.white.opacity(0.08)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.9
                )
        )
        .shadow(color: .black.opacity(0.24), radius: 22, y: 10)
    }

    private func playbackProgressAndButtons(width: CGFloat?, isActive: Bool) -> some View {
        VStack(spacing: 8) {
            LiveProgressScrubberView(
                media: media,
                fillColor: .white,
                idleTrackOpacity: 0.22,
                timestampOpacity: 0.68,
                barHeightIdle: 4.2,
                barHeightActive: 6.5,
                isActive: isActive
            )

            HStack(spacing: 28) {
                Button { media.previousTrack() } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                }
                .buttonStyle(.plain)

                Button { media.togglePlayPause() } label: {
                    Image(systemName: media.state.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 21, weight: .bold))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Button { media.nextTrack() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: width)
    }

    private func largeAlbumArt(size: CGFloat, cornerRadius: CGFloat) -> some View {
        Group {
            if let art = media.artworkImage {
                Image(nsImage: art)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.16), Color.white.opacity(0.06)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: size, height: size)
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: 52, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.45))
                    )
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(Color.white.opacity(0.28), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.38), radius: 22, y: 10)
    }

    private func upcomingExamBanner(_ exam: ExamItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "graduationcap.fill")
                .font(.system(size: 18))
                .foregroundStyle(exam.urgency().accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(exam.examType) · \(exam.courseCode) (\(exam.countdownText()))")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(.white)
                Text("\(exam.courseName) · \(exam.shortDateString) \(exam.startTimeString)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(TahoeLiquidGlassSurface(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.32), lineWidth: 0.8))
    }

    private var bottomControlDock: some View {
        HStack(spacing: 8) {
            // Only show the 3-mode music switcher when a track is active;
            // when no music is playing, keep the clean native macOS Lock Screen look (Mode 1 only)!
            if media.state.hasActiveTrack {
                HStack(spacing: 4) {
                    ForEach(LockScreenStyle.allCases) { style in
                        let active = (effectiveStyle == style)
                        Button {
                            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                settings.lockScreenStyle = style
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: style.icon)
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text(style.rawValue)
                                    .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                            }
                            .foregroundStyle(active ? .black : .white.opacity(0.88))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6.5)
                            .background {
                                if active {
                                    Capsule()
                                        .fill(Color.white)
                                        .matchedGeometryEffect(id: "lockTabPill", in: lockTabNS)
                                }
                            }
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4)
                .background(TahoeLiquidGlassSurface(cornerRadius: 999).equatable())
                .overlay(Capsule().stroke(Color.white.opacity(0.32), lineWidth: 0.7))
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }

            Button(action: onUnlock) {
                Label("Mở khóa (Esc)", systemImage: "lock.open.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8.5)
                    .background(TahoeLiquidGlassSurface(cornerRadius: 999).equatable())
                    .overlay(Capsule().stroke(Color.white.opacity(0.32), lineWidth: 0.7))
            }
            .buttonStyle(.plain)

            Button(action: onSleepDisplay) {
                Image(systemName: "moon.zzz.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: 33, height: 33)
                    .background(TahoeLiquidGlassSurface(cornerRadius: 999).equatable())
                    .overlay(Circle().stroke(Color.white.opacity(0.32), lineWidth: 0.7))
            }
            .buttonStyle(.plain)
            .help("Tắt màn hình & khóa máy macOS")
        }
        .opacity(isHoveringControls ? 1.0 : 0.84)
        .animation(.easeOut(duration: 0.18), value: isHoveringControls)
        .onHover { isHoveringControls = $0 }
    }
}

// MARK: - Crystal-Clear macOS 26 Tahoe Liquid Glass Surface

private struct TahoeLiquidGlassSurface: NSViewRepresentable, Equatable {
    let cornerRadius: CGFloat

    nonisolated static func == (lhs: TahoeLiquidGlassSurface, rhs: TahoeLiquidGlassSurface) -> Bool {
        lhs.cornerRadius == rhs.cornerRadius
    }

    func makeNSView(context: Context) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: .zero)
            glass.style = .clear
            glass.cornerRadius = cornerRadius
            glass.tintColor = NSColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 0.05)
            return glass
        } else {
            let blur = NSVisualEffectView(frame: .zero)
            blur.material = .hudWindow
            blur.blendingMode = .withinWindow
            blur.state = .active
            blur.wantsLayer = true
            blur.layer?.cornerRadius = cornerRadius
            blur.layer?.masksToBounds = true
            return blur
        }
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if #available(macOS 26.0, *), let glass = nsView as? NSGlassEffectView {
            if glass.cornerRadius != cornerRadius {
                glass.cornerRadius = cornerRadius
            }
        } else if nsView.layer?.cornerRadius != cornerRadius {
            nsView.layer?.cornerRadius = cornerRadius
        }
    }
}

// MARK: - Hardware-Accelerated Looping macOS Lock Screen Aerial Video Backdrop

private final class AerialVideoHostView: NSView {
    private var queuePlayer: AVQueuePlayer?
    private var playerLooper: AVPlayerLooper?
    private let playerLayer = AVPlayerLayer()
    private var currentURL: URL?
    private var desiredPlaying: Bool = false
    private var deferredStateWorkItem: DispatchWorkItem?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspectFill
        layer?.addSublayer(playerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }

    func configure(url: URL, isPlaying: Bool) {
        if currentURL != url {
            currentURL = url
            playerLooper?.disableLooping()
            playerLooper = nil
            queuePlayer?.pause()

            let item = AVPlayerItem(url: url)
            let qp = AVQueuePlayer(playerItem: item)
            qp.isMuted = true
            qp.actionAtItemEnd = .none
            let looper = AVPlayerLooper(player: qp, templateItem: item)
            self.queuePlayer = qp
            self.playerLooper = looper
            playerLayer.player = qp
            desiredPlaying = isPlaying
            if isPlaying {
                qp.play()
            }
            return
        }

        guard desiredPlaying != isPlaying else { return }
        desiredPlaying = isPlaying
        deferredStateWorkItem?.cancel()

        // Defer pause/play slightly past the 0.20s GPU crossfade so CoreMedia decoder state transitions
        // NEVER block the main thread during the tab-switch animation!
        let delay: TimeInterval = isPlaying ? 0.04 : 0.26
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.desiredPlaying {
                self.queuePlayer?.play()
            } else {
                self.queuePlayer?.pause()
            }
        }
        deferredStateWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

private struct AerialVideoBackdropView: NSViewRepresentable {
    let url: URL
    let isPlaying: Bool

    func makeNSView(context: Context) -> AerialVideoHostView {
        let view = AerialVideoHostView(frame: .zero)
        view.configure(url: url, isPlaying: isPlaying)
        return view
    }

    func updateNSView(_ nsView: AerialVideoHostView, context: Context) {
        nsView.configure(url: url, isPlaying: isPlaying)
    }
}

// MARK: - Isolated Clock Header (only redraws 1x/minute!)

private struct LockScreenClockHeader: View {
    let dateSize: CGFloat
    let clockSize: CGFloat

    var body: some View {
        TimelineView(.everyMinute) { timeline in
            let now = timeline.date
            VStack(spacing: 2) {
                Text(Self.vietnameseDateHeader(now))
                    .font(.system(size: dateSize, weight: .semibold, design: .serif))
                    .foregroundStyle(.white.opacity(0.88))
                Text(Self.clockString(now))
                    .font(.system(size: clockSize, weight: .bold, design: .serif))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.95))
            }
            .shadow(color: .black.opacity(0.32), radius: 10, y: 3)
        }
    }

    private static func clockString(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt.string(from: date)
    }

    private static func vietnameseDateHeader(_ date: Date) -> String {
        let cal = Calendar.current
        let wd = cal.component(.weekday, from: date)
        let dayName: String
        switch wd {
        case 1: dayName = "Chủ Nhật"
        case 2: dayName = "Thứ Hai"
        case 3: dayName = "Thứ Ba"
        case 4: dayName = "Thứ Tư"
        case 5: dayName = "Thứ Năm"
        case 6: dayName = "Thứ Sáu"
        default: dayName = "Thứ Bảy"
        }
        let d = cal.component(.day, from: date)
        let m = cal.component(.month, from: date)
        return "\(dayName), \(d) Tháng \(m)"
    }
}

// MARK: - Ultra-fast Pre-Blurred GPU Backdrop (Equatable: 0% work on 0.25s progress ticks!)

@MainActor
private final class BlurredBackdropCache {
    static let shared = BlurredBackdropCache()
    private var cache: [String: NSImage] = [:]
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    func softBlurredImage(from source: NSImage, key: String, blurRadius: CGFloat) -> NSImage {
        let cacheKey = "\(key)_\(Int(blurRadius))"
        if let existing = cache[cacheKey] { return existing }

        let tinySize = NSSize(width: 96, height: 96)
        let tinyImg = NSImage(size: tinySize)
        tinyImg.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .medium
        source.draw(in: NSRect(origin: .zero, size: tinySize), from: .zero, operation: .copy, fraction: 1.0)
        tinyImg.unlockFocus()

        guard let tiff = tinyImg.tiffRepresentation,
              let ciInput = CIImage(data: tiff) else {
            return source
        }

        let clamped = ciInput.clampedToExtent()
        let blurred = clamped.applyingGaussianBlur(sigma: Double(blurRadius))
            .cropped(to: ciInput.extent)

        guard let cgOut = ciContext.createCGImage(blurred, from: ciInput.extent) else {
            return tinyImg
        }
        let outImg = NSImage(cgImage: cgOut, size: tinySize)
        if cache.count > 12 { cache.removeAll() }
        cache[cacheKey] = outImg
        return outImg
    }
}

private struct LockScreenBackdropView: View, Equatable {
    let style: LockScreenStyle
    let artworkImage: NSImage?
    let artworkURL: String?
    let accentColor: Color
    let wallpaperImage: NSImage?
    let aerialVideoURL: URL?
    let isLockScreenVisible: Bool
    let size: CGSize

    nonisolated static func == (lhs: LockScreenBackdropView, rhs: LockScreenBackdropView) -> Bool {
        lhs.style == rhs.style &&
        lhs.artworkURL == rhs.artworkURL &&
        (lhs.artworkImage != nil) == (rhs.artworkImage != nil) &&
        (lhs.wallpaperImage != nil) == (rhs.wallpaperImage != nil) &&
        lhs.aerialVideoURL == rhs.aerialVideoURL &&
        lhs.isLockScreenVisible == rhs.isLockScreenVisible &&
        lhs.size == rhs.size
    }

    var body: some View {
        ZStack {
            // Base deep backdrop
            Color(red: 0.06, green: 0.06, blue: 0.08)

            // Layer 1: Persistent macOS Lock Screen Aerial / Wallpaper (NEVER torn down on tab switch -> 0ms switch!)
            Group {
                if let videoURL = aerialVideoURL {
                    AerialVideoBackdropView(
                        url: videoURL,
                        isPlaying: isLockScreenVisible && style == .widget
                    )
                    .frame(width: size.width, height: size.height)
                } else if let wp = wallpaperImage {
                    Image(nsImage: wp)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size.width, height: size.height)
                        .clipped()
                } else {
                    LinearGradient(
                        colors: [Color(red: 0.08, green: 0.11, blue: 0.18), Color(red: 0.04, green: 0.05, blue: 0.09)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }
            .opacity(style == .widget ? 1.0 : 0.0)
            .allowsHitTesting(false)

            // Layer 2: Unified pre-blurred Album Artwork for Lyrics & Bìa nhạc (ONE cached blur -> 0ms switch!)
            Group {
                if let art = artworkImage {
                    let soft = BlurredBackdropCache.shared.softBlurredImage(
                        from: art,
                        key: artworkURL ?? "art",
                        blurRadius: 10
                    )
                    Image(nsImage: soft)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size.width, height: size.height)
                        .clipped()
                } else {
                    RadialGradient(
                        colors: [accentColor.opacity(0.32), Color.black],
                        center: .center,
                        startRadius: 40,
                        endRadius: 640
                    )
                }
            }
            .opacity(style == .widget ? 0.0 : (style == .artwork ? 0.74 : 0.56))
            .allowsHitTesting(false)

            // Gentle unified depth scrim
            LinearGradient(
                colors: [
                    Color.black.opacity(style == .widget ? 0.22 : 0.32),
                    Color.black.opacity(style == .widget ? 0.08 : 0.18),
                    Color.black.opacity(style == .widget ? 0.28 : 0.44)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
        }
        .animation(.easeOut(duration: 0.22), value: style)
        .frame(width: size.width, height: size.height)
        .clipped()
    }
}

// MARK: - Isolated 120fps Spotify-Style Lyrics Column (fixed font size -> zero diagonal skew, zero lag!)

private struct LockScreenLyricsPanel: View {
    var media: MediaMonitor
    var lyrics: LyricsService
    let hasActiveTrack: Bool
    let trackTitle: String
    let lines: [LyricLine]
    let isSynced: Bool
    let isLoading: Bool
    let isActive: Bool
    let onSeekToSeconds: (Double) -> Void

    var body: some View {
        Group {
            if !hasActiveTrack {
                VStack(spacing: 8) {
                    Image(systemName: "music.mic")
                        .font(.system(size: 28))
                        .foregroundStyle(.white.opacity(0.4))
                    Text("Bật nhạc trên Spotify, Apple Music hoặc YouTube để hiện lời bài hát")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoading {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("Đang tìm lời bài hát...")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if lines.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "quote.bubble")
                        .font(.system(size: 26))
                        .foregroundStyle(.white.opacity(0.38))
                    Text("Chưa có lời đồng bộ cho bài này")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                    Text(trackTitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.45))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SmoothLyricsView(
                    media: media,
                    lyrics: lyrics,
                    lines: lines,
                    fontSize: 22,
                    lineSpacing: 18,
                    horizontalPadding: 8,
                    isActive: isActive,
                    syncOffset: lyrics.currentTrackOffset,
                    onSeekToSeconds: onSeekToSeconds
                )
                .overlay(alignment: .bottomTrailing) {
                    if isSynced {
                        LyricsOffsetPillView(lyrics: lyrics, compact: false)
                            .padding(.trailing, 6)
                            .padding(.bottom, 4)
                    }
                }
            }
        }
    }
}
