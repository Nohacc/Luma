import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct NotchRootView: View {
    var vm: NotchViewModel
    var media: MediaMonitor
    var exams: ExamStore
    var battery: BatteryMonitor
    var shelf: ShelfStore
    var hud: SystemHUDMonitor
    var clipboard: ClipboardStore
    var settings: AppSettings
    var onOpenSettings: () -> Void
    var onShowDropBox: () -> Void
    var onOpenLockScreen: () -> Void

    @Namespace private var tabNamespace
    @State private var confirmQuit = false
    @State private var confirmQuitWorkItem: DispatchWorkItem?

    var body: some View {
        // Synchronized with the GPU CAShapeLayer mask in NotchContainerNSView!
        ZStack(alignment: .top) {
            // Collapsed strip (hidden while expanded OR while a transient HUD/Toast banner is active)
            collapsedContent
                .frame(width: vm.collapsedWidth, height: vm.collapsedHeight)
                .offset(x: vm.collapsedCenterOffsetX)
                .opacity((vm.isExpanded || vm.hasTransientBanner) ? 0 : 1)
                .allowsHitTesting(!vm.isExpanded && !vm.hasTransientBanner)
                .animation(.easeOut(duration: (vm.isExpanded || vm.hasTransientBanner) ? 0.10 : 0.22), value: vm.isExpanded || vm.hasTransientBanner)

            // Compact Transient Banner (Volume/Brightness HUD or Clipboard Toast below the physical notch!)
            if !vm.isExpanded, let activeHUD = hud.activeHUD {
                VStack(spacing: 0) {
                    Spacer().frame(height: vm.hasPhysicalNotch ? min(vm.physicalNotchHeight, 32) : 14)
                    NotchHUDBannerView(hud: activeHUD)
                }
                .frame(width: vm.bannerWidth, height: vm.bannerHeight, alignment: .top)
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .top)))
            } else if !vm.isExpanded, let toast = clipboard.activeToast {
                VStack(spacing: 0) {
                    Spacer().frame(height: vm.hasPhysicalNotch ? min(vm.physicalNotchHeight, 32) : 14)
                    NotchClipboardToastView(toast: toast) {
                        clipboard.dismissToastImmediately()
                        vm.selectedTab = .clipboard
                        NotchPanelController.shared.expand()
                    }
                }
                .frame(width: vm.bannerWidth, height: vm.bannerHeight, alignment: .top)
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .top)))
            }

            // Expanded dashboard (smoothly fades & gently scales inside the GPU CABasicAnimation mask!)
            expandedContent
                .overlay(alignment: .bottom) {
                    if vm.isExpanded, let activeHUD = hud.activeHUD {
                        NotchHUDBannerView(hud: activeHUD)
                            .frame(width: 260, height: 34)
                            .background(Color.black.opacity(0.76), in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.7))
                            .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
                            .padding(.bottom, 10)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                            .allowsHitTesting(false)
                    }
                }
                .animation(.spring(response: 0.24, dampingFraction: 0.86), value: hud.activeHUD != nil)
                .frame(width: vm.expandedWidth, height: vm.expandedHeight, alignment: .top)
                .opacity(vm.isExpanded ? 1 : 0)
                .scaleEffect(vm.isExpanded ? 1.0 : 0.94, anchor: .top)
                .allowsHitTesting(vm.isExpanded)
                .animation(
                    vm.isExpanded
                        ? .timingCurve(0.16, 1.0, 0.30, 1.0, duration: 0.32)
                        : .easeOut(duration: 0.12),
                    value: vm.isExpanded
                )
        }
        .padding(.top, vm.hasPhysicalNotch ? 0 : 6)
        .frame(width: vm.canvasWidth, height: vm.canvasHeight, alignment: .top)
        .onChange(of: media.state.hasActiveTrack) { _, _ in
            if !vm.isExpanded { NotchPanelController.shared.refreshNotchShape(animated: true) }
        }
        .onChange(of: exams.upcomingExams.count) { _, _ in
            NotchPanelController.shared.refreshNotchShape(animated: true)
        }
        .onChange(of: vm.selectedTab) { _, _ in
            if vm.isExpanded { NotchPanelController.shared.refreshNotchShape(animated: true) }
        }
        .onChange(of: media.artworkAccentColor) { _, newColor in
            NotchPanelController.shared.refreshAmbientTint(media.state.hasActiveTrack ? newColor : .white)
            NotchPanelController.shared.refreshMediaGlowRim(
                isPlaying: media.state.hasActiveTrack && media.state.isPlaying,
                color: newColor
            )
        }
        .onChange(of: media.state.hasActiveTrack) { _, hasTrack in
            NotchPanelController.shared.refreshAmbientTint(hasTrack ? media.artworkAccentColor : .white)
            NotchPanelController.shared.refreshMediaGlowRim(
                isPlaying: hasTrack && media.state.isPlaying,
                color: media.artworkAccentColor
            )
        }
        .onChange(of: media.state.isPlaying) { _, playing in
            NotchPanelController.shared.refreshMediaGlowRim(
                isPlaying: media.state.hasActiveTrack && playing,
                color: media.artworkAccentColor
            )
        }
    }

    // MARK: - Collapsed State

    @ViewBuilder
    private var collapsedContent: some View {
        if vm.hasPhysicalNotch {
            notchedCollapsedContent
        } else {
            nonNotchedCollapsedContent
        }
    }

    /// Non-notched displays (MacBook Air M1, iMac, external monitors):
    /// - Idle: sleek floating capsule (164×28) with Luma wave emblem + live clock · battery % + micro battery ring
    /// - Now Playing: floating capsule (264×30) with spinning vinyl left + Title · Artist center + 5-bar waveform right
    private var nonNotchedCollapsedContent: some View {
        let upcomingExam = exams.upcomingExams.first

        return Group {
            if media.state.hasActiveTrack {
                // State 2 — Music Playing (MacBook Pro OLED Compact Capsule: 228×36)
                HStack(spacing: 8) {
                    miniAlbumThumbView(diameter: 26)

                    HStack(spacing: 4) {
                        Text(media.state.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        if !media.state.subtitle.isEmpty {
                            Text("— \(media.state.subtitle)")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.48))
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipped()

                    if let exam = upcomingExam {
                        let urgency = exam.urgency()
                        Text(exam.compactPillText())
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(urgency.accentColor)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(urgency.accentColor.opacity(0.16), in: Capsule())
                            .lineLimit(1)
                    }

                    if settings.showMediaVisualizer {
                        AudioWaveformView(
                            isPlaying: media.state.isPlaying && !vm.isExpanded,
                            barCount: 5,
                            maxHeight: 15.5,
                            barWidth: 2.3,
                            spacing: 2.2,
                            accentColor: media.artworkAccentColor
                        )
                    }
                }
                .padding(.leading, 6)
                .padding(.trailing, 12)
            } else {
                // State 1 — Idle (MacBook Pro OLED Pill: 146×34 — Luma waveform emblem + emerald dot | battery ring + %)
                HStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [Color(red: 0.36, green: 0.72, blue: 1.0), Color(red: 0.64, green: 0.44, blue: 1.0)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )

                        Circle()
                            .fill(Color(red: 0.24, green: 0.88, blue: 0.52))
                            .frame(width: 5.5, height: 5.5)
                            .shadow(color: Color(red: 0.24, green: 0.88, blue: 0.52).opacity(0.80), radius: 3.5)
                    }

                    Spacer(minLength: 10)

                    if let exam = upcomingExam {
                        let urgency = exam.urgency()
                        Text("\(exam.courseCode) · \(exam.compactPillText())")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(urgency.accentColor)
                            .lineLimit(1)
                    } else {
                        HStack(spacing: 6) {
                            ZStack {
                                Circle()
                                    .stroke(Color.white.opacity(0.20), lineWidth: 1.8)
                                Circle()
                                    .trim(from: 0, to: CGFloat(max(0.04, min(1.0, Double(battery.percentage) / 100.0))))
                                    .stroke(
                                        battery.isCharging
                                            ? Color(red: 0.24, green: 0.88, blue: 0.52)
                                            : (battery.percentage <= 20 ? Color.orange : Color.white.opacity(0.95)),
                                        style: StrokeStyle(lineWidth: 1.9, lineCap: .round)
                                    )
                                    .rotationEffect(.degrees(-90))
                            }
                            .frame(width: 14.5, height: 14.5)

                            Text("\(battery.percentage)%")
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(
                                    battery.percentage <= 20
                                        ? Color.orange.opacity(0.96)
                                        : Color.white.opacity(0.92)
                                )
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                }
                .padding(.horizontal, 14)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var notchedCollapsedContent: some View {
        let leftMode = MenuBarOverlapDetector.shared.leftWingMode
        let hasTrack = media.state.hasActiveTrack
        let showLeftArt = hasTrack && leftMode != .hidden
        let showLeftIdle = !hasTrack && settings.showIdleAmbientWings && leftMode != .hidden
        let showRightWave = hasTrack && settings.showMediaVisualizer
        let showRightIdleBattery = !hasTrack && settings.showIdleAmbientWings && exams.upcomingExams.first == nil
        let upcomingExam = exams.upcomingExams.first
        let leftWingW = vm.collapsedLeftWingWidth
        let rightWingW = vm.collapsedRightWingWidth

        return HStack(spacing: 0) {
            // Left ear: spinning vinyl album art (playing) OR Luma emblem + emerald dot (idle ambient)
            // Automatically collapses cleanly to 0px when Chrome / long menu bar reaches the notch!
            HStack(spacing: 5) {
                if showLeftArt {
                    miniAlbumThumb
                        .padding(.leading, 9)
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                } else if showLeftIdle {
                    HStack(spacing: 5) {
                        Image(systemName: "waveform")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [Color(red: 0.36, green: 0.72, blue: 1.0), Color(red: 0.64, green: 0.44, blue: 1.0)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        Circle()
                            .fill(Color(red: 0.24, green: 0.88, blue: 0.52))
                            .frame(width: 5.5, height: 5.5)
                            .shadow(color: Color(red: 0.24, green: 0.88, blue: 0.52).opacity(0.75), radius: 3)
                    }
                    .padding(.leading, leftMode == .compact ? 7 : 11)
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
                Spacer(minLength: 0)
            }
            .frame(width: leftWingW)

            Spacer(minLength: vm.physicalNotchWidth)

            // Right ear: glowing 5-bar waveform (playing) OR micro battery ring + % (idle ambient) + exam pill
            HStack(spacing: 6) {
                Spacer(minLength: 0)

                if let exam = upcomingExam {
                    let urgency = exam.urgency()
                    Text(exam.compactPillText())
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(urgency.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(urgency.accentColor.opacity(0.16), in: Capsule())
                        .overlay(Capsule().stroke(urgency.accentColor.opacity(0.35), lineWidth: 0.6))
                        .lineLimit(1)
                }

                if showRightWave {
                    AudioWaveformView(
                        isPlaying: media.state.isPlaying && !vm.isExpanded,
                        barCount: 5,
                        maxHeight: 14,
                        barWidth: 2.2,
                        spacing: 2.2,
                        accentColor: media.artworkAccentColor
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                } else if showRightIdleBattery {
                    HStack(spacing: 4.5) {
                        ZStack {
                            Circle()
                                .stroke(Color.white.opacity(0.18), lineWidth: 1.5)
                            Circle()
                                .trim(from: 0, to: CGFloat(max(0.04, min(1.0, Double(battery.percentage) / 100.0))))
                                .stroke(
                                    battery.percentage <= 20
                                        ? Color.orange
                                        : Color(red: 0.24, green: 0.88, blue: 0.52),
                                    style: StrokeStyle(lineWidth: 1.6, lineCap: .round)
                                )
                                .rotationEffect(.degrees(-90))
                        }
                        .frame(width: 12.5, height: 12.5)

                        Text("\(battery.percentage)%")
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(
                                battery.percentage <= 20
                                    ? Color.orange.opacity(0.95)
                                    : Color(red: 0.42, green: 0.94, blue: 0.62)
                            )
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
            }
            .padding(.trailing, rightWingW > 0 ? 10 : 0)
            .frame(width: rightWingW)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var miniAlbumThumb: some View {
        miniAlbumThumbView(diameter: 24)
    }

    @ViewBuilder
    private func miniAlbumThumbView(diameter: CGFloat) -> some View {
        let shouldSpin = media.state.isPlaying && !vm.isExpanded
        let artSize = diameter - 3.0
        let ringSize = diameter - 1.5
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldSpin)) { timeline in
            let angle = shouldSpin
                ? Angle.degrees((timeline.date.timeIntervalSinceReferenceDate * 36.0).truncatingRemainder(dividingBy: 360.0))
                : .zero

            ZStack {
                if let img = media.artworkImage {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: artSize, height: artSize)
                        .clipShape(Circle())
                } else {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [Color.purple.opacity(0.85), Color.blue.opacity(0.85)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: artSize, height: artSize)
                        .overlay(
                            Image(systemName: "music.note")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(.white)
                        )
                }

                // Subtle vinyl center pinhole
                Circle()
                    .fill(Color.black.opacity(0.75))
                    .frame(width: 3.4, height: 3.4)
            }
            .rotationEffect(angle)
            .overlay {
                // Live circular progress ring tracing clockwise from 12 o'clock (0% -> 100%)
                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(0.18), lineWidth: 1.5)
                    Circle()
                        .trim(from: 0, to: CGFloat(media.state.duration > 0 ? media.state.interpolatedProgress(at: timeline.date) : 1.0))
                        .stroke(media.artworkAccentColor, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: ringSize, height: ringSize)
            }
        }
        .frame(width: diameter, height: diameter)
    }

    // MARK: - Expanded State

    private var expandedContent: some View {
        VStack(spacing: 0) {
            // Top bar flanking physical camera notch
            HStack(spacing: 8) {
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.25, green: 0.65, blue: 1.0), Color(red: 0.55, green: 0.35, blue: 0.98)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 17, height: 17)
                        .overlay(
                            Image(systemName: "waveform")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                        )

                    Circle()
                        .fill(media.state.isPlaying ? Color.green : Color.green.opacity(0.55))
                        .frame(width: 6, height: 6)
                }

                Spacer()

                HStack(spacing: 4) {
                    Button(action: onOpenLockScreen) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Mở Màn hình khóa Luma")

                    Button {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                            vm.isCameraMirrorOpen.toggle()
                        }
                        NotchPanelController.shared.refreshNotchShape(animated: true)
                        if vm.isCameraMirrorOpen {
                            CameraMirrorManager.shared.start()
                        } else {
                            CameraMirrorManager.shared.stop()
                        }
                    } label: {
                        Image(systemName: vm.isCameraMirrorOpen ? "camera.fill" : "camera")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(vm.isCameraMirrorOpen ? Color.green : .white.opacity(0.75))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(vm.isCameraMirrorOpen ? "Tắt camera soi gương" : "Soi camera trước")

                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Cài đặt Luma")

                    Button {
                        vm.isPinned.toggle()
                    } label: {
                        Image(systemName: vm.isPinned ? "pin.fill" : "pin")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(vm.isPinned ? Color.orange : .white.opacity(0.75))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(vm.isPinned ? "Bỏ ghim Luma" : "Ghim mở Luma")

                    Button {
                        if confirmQuit {
                            confirmQuitWorkItem?.cancel()
                            NSApp.terminate(nil)
                        } else {
                            confirmQuit = true
                            confirmQuitWorkItem?.cancel()
                            let item = DispatchWorkItem {
                                confirmQuit = false
                            }
                            confirmQuitWorkItem = item
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: item)
                        }
                    } label: {
                        if confirmQuit {
                            Text("Thoát?")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Color(red: 0.92, green: 0.28, blue: 0.28), in: Capsule())
                        } else {
                            Image(systemName: "power")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Color(red: 1.0, green: 0.44, blue: 0.44).opacity(0.88))
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                    .help(confirmQuit ? "Bấm lần nữa để thoát Luma" : "Thoát Luma (bấm 2 lần)")
                }
            }
            .padding(.horizontal, 26)
            .frame(height: vm.hasPhysicalNotch ? min(vm.physicalNotchHeight, 32) : 28)
            .zIndex(10)

            // Native macOS-style sliding segmented tab bar
            HStack(spacing: 10) {
                if vm.isCameraMirrorOpen || vm.selectedTab == .music || vm.selectedTab == .clipboard {
                    Spacer(minLength: 0)
                }

                HStack(spacing: 2.5) {
                    ForEach(NotchTab.allCases) { tab in
                        let active = (!vm.isCameraMirrorOpen && vm.selectedTab == tab)
                        Button {
                            let wasCameraOpen = vm.isCameraMirrorOpen
                            if tab != .clipboard {
                                NotchPanelController.shared.releaseTextInputFocus()
                            }
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                                vm.selectedTab = tab
                                vm.isCameraMirrorOpen = false
                            }
                            if wasCameraOpen {
                                CameraMirrorManager.shared.stop()
                                NotchPanelController.shared.refreshNotchShape(animated: true)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(tab.rawValue)
                                    .font(.system(size: 11, weight: active ? .semibold : .medium))
                                if tab == .shelf && !shelf.items.isEmpty {
                                    Text("\(shelf.items.count)")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .padding(.horizontal, 4.5)
                                        .padding(.vertical, 0.5)
                                        .background(active ? Color.black.opacity(0.15) : Color.white.opacity(0.16), in: Capsule())
                                }
                            }
                            .foregroundStyle(active ? Color.black : Color.white.opacity(0.72))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background {
                                if active {
                                    Capsule()
                                        .fill(
                                            LinearGradient(
                                                colors: [.white, Color.white.opacity(0.88)],
                                                startPoint: .top,
                                                endPoint: .bottom
                                            )
                                        )
                                        .shadow(color: Color.white.opacity(0.24), radius: 4, y: 1)
                                        .matchedGeometryEffect(id: "activeTabPill", in: tabNamespace)
                                }
                            }
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(Color.white.opacity(0.10), in: Capsule())
                .overlay(
                    Capsule()
                        .stroke(
                            LinearGradient(
                                colors: [Color.white.opacity(0.28), Color.white.opacity(0.06)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.7
                        )
                )

                Spacer(minLength: 0)

                if !vm.isCameraMirrorOpen && (vm.selectedTab == .exams || vm.selectedTab == .tkb) {
                    HStack(spacing: 6) {
                        Button {
                            importICSFile()
                        } label: {
                            Label(".ics", systemImage: "plus")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4.5)
                                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(Color.white.opacity(0.24), lineWidth: 0.7)
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Nhập TKB hoặc Lịch thi từ tệp .ics")

                        Button {
                            exams.syncFromAppleCalendar()
                        } label: {
                            Image(systemName: "calendar.badge.clock")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(exams.calendarAuthorized ? Color.green : .white.opacity(0.84))
                                .frame(width: 26, height: 24)
                                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help("Đồng bộ từ Apple Calendar")
                    }
                } else if !vm.isCameraMirrorOpen && vm.selectedTab == .shelf {
                    Button {
                        onShowDropBox()
                    } label: {
                        Label("Hộp tệp", systemImage: "rectangle.portrait.and.arrow.right")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4.5)
                            .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Mở Hộp tệp nổi")
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 2)
            .padding(.bottom, 10)
            .zIndex(10)

            // Active Tab Content (or Quick Front Camera Mirror)
            ZStack {
                if vm.isCameraMirrorOpen {
                    CameraMirrorView(camera: CameraMirrorManager.shared) {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                            vm.isCameraMirrorOpen = false
                        }
                        CameraMirrorManager.shared.stop()
                        NotchPanelController.shared.refreshNotchShape(animated: true)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                } else {
                    switch vm.selectedTab {
                    case .music:
                        MusicTabView(
                            media: media,
                            exams: exams,
                            battery: battery,
                            settings: settings,
                            isVisible: vm.isExpanded && !vm.isCameraMirrorOpen,
                            onTapExamCard: {
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                                    vm.selectedTab = exams.upcomingExams.isEmpty && !exams.classes.isEmpty ? .tkb : .exams
                                }
                            }
                        )
                        .transition(.opacity)
                    case .tkb:
                        TKBTabView(
                            exams: exams,
                            onImportICS: importICSFile
                        )
                        .transition(.opacity)
                    case .exams:
                        ExamsTabView(
                            exams: exams,
                            onImportICS: importICSFile
                        )
                        .transition(.opacity)
                    case .shelf:
                        ShelfTabView(
                            shelf: shelf,
                            exams: exams,
                            onShowDropBox: onShowDropBox
                        )
                        .transition(.opacity)
                    case .clipboard:
                        ClipboardTabView(store: clipboard)
                            .transition(.opacity)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
        }
    }

    private func importICSFile() {
        vm.isModalOpen = true
        let panel = NSOpenPanel()
        panel.title = "Chọn tệp TKB hoặc Lịch thi (.ics)"
        panel.allowedContentTypes = [UTType(filenameExtension: "ics") ?? .data]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.level = .floating

        let response = panel.runModal()
        vm.isModalOpen = false
        if response == .OK {
            for url in panel.urls {
                _ = exams.importICS(from: url)
            }
        }
    }
}
