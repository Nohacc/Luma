import AppKit
import SwiftUI

struct MusicTabView: View {
    var media: MediaMonitor
    var exams: ExamStore
    var battery: BatteryMonitor
    var settings: AppSettings
    var isVisible: Bool = true
    var onTapExamCard: () -> Void

    @State private var isDraggingScrubber = false
    @State private var dragFraction: Double = 0
    @State private var showLyricsCard = false
    @Namespace private var sourceNamespace

    private var lyrics: LyricsService { LyricsService.shared }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            mediaColumn
                .frame(maxWidth: .infinity, alignment: .leading)

            // Right card:
            // - Way 1 (Cách 1): Default shows Exam / TKB / StandBy Clock; clicking the Lyrics pill flips smoothly to live synced lyrics!
            Group {
                if showLyricsCard && media.state.hasActiveTrack {
                    CompactLyricsPanel(
                        media: media,
                        lyrics: lyrics,
                        lines: lyrics.lines,
                        isSynced: lyrics.isSynced,
                        isLoading: lyrics.isLoading,
                        isActive: isVisible && showLyricsCard,
                        isDraggingScrubber: isDraggingScrubber,
                        dragFraction: dragFraction,
                        accentColor: media.artworkAccentColor,
                        onSeekToSeconds: { sec in
                            if media.state.duration > 0 {
                                media.seek(to: sec / media.state.duration)
                            }
                        }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                } else if let upcoming = exams.upcomingExams.first {
                    nextExamGlanceCard(exam: upcoming)
                        .transition(.opacity)
                } else if let glance = exams.nextClassGlance {
                    todayClassGlanceCard(glance: glance)
                        .transition(.opacity)
                } else {
                    standByClockBatteryCard
                        .transition(.opacity)
                }
            }
            .frame(width: 214)
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: showLyricsCard)
        }
        .frame(maxHeight: .infinity)
        .onChange(of: media.state.title) { _, _ in
            if showLyricsCard && media.state.hasActiveTrack {
                lyrics.ensureLyrics(title: media.state.title, artist: media.state.subtitle, duration: media.state.duration)
            }
        }
        .onChange(of: media.state.hasActiveTrack) { _, hasTrack in
            if !hasTrack {
                showLyricsCard = false
            }
        }
    }

    private var mediaColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Top row: Album Artwork + Track Info + Apple-style Compact 6-bar Equalizer
            HStack(alignment: .center, spacing: 11) {
                albumArtwork

                VStack(alignment: .leading, spacing: 3.5) {
                    VStack(alignment: .leading, spacing: 2.5) {
                        Text(media.state.hasActiveTrack ? media.state.title : "Chưa có nhạc đang phát")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        if media.state.hasActiveTrack && !media.state.subtitle.isEmpty {
                            Text(media.state.subtitle)
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(.white.opacity(0.60))
                                .lineLimit(1)
                        }
                    }

                    // Source switcher pills (dimmed & disabled when source has no active video/track)
                    HStack(spacing: 3.5) {
                        ForEach(media.availableSources) { src in
                            let selectable = media.isSourceSelectable(src)
                            let isSelected = selectable && (
                                (media.state.hasActiveTrack && media.state.source == src)
                                || (!media.state.hasActiveTrack && media.preferredSource == src)
                            )
                            Button {
                                media.selectSource(src)
                            } label: {
                                HStack(spacing: 2) {
                                    Image(systemName: sourceSymbol(src))
                                        .font(.system(size: 7.5, weight: .bold))
                                    Text(media.displayLabel(for: src))
                                        .font(.system(size: 8.5, weight: .semibold))
                                        .lineLimit(1)
                                        .fixedSize()
                                }
                                .foregroundStyle(sourceForeground(src, active: isSelected, selectable: selectable))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2.5)
                                .background {
                                    if isSelected {
                                        Capsule()
                                            .fill(sourceBackground(src, active: true))
                                            .matchedGeometryEffect(id: "activeSourcePill", in: sourceNamespace)
                                    } else {
                                        Capsule()
                                            .fill(Color.white.opacity(selectable ? 0.06 : 0.03))
                                    }
                                }
                                .opacity(selectable ? 1.0 : 0.42)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(!selectable)
                        }
                    }
                    .animation(.spring(response: 0.26, dampingFraction: 0.85), value: media.state.source)
                    .padding(.top, 1)
                }

                Spacer(minLength: 4)

                // Apple iOS Dynamic Island compact 6-bar equalizer tinted with real album cover color
                if settings.showMediaVisualizer && media.state.hasActiveTrack {
                    AudioWaveformView(
                        isPlaying: media.state.isPlaying && isVisible,
                        barCount: 6,
                        maxHeight: 18,
                        barWidth: 2.4,
                        spacing: 2.2,
                        accentColor: media.artworkAccentColor
                    )
                }
            }

            // Optional 1-line tip if Safari/Chrome blocks JS from Apple Events
            if media.state.source == .youtubeSafari && media.safariJSBlocked {
                HStack(spacing: 5) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.orange)
                    Text("Bật Safari → Develop → Allow JS from Apple Events để hiện tiến trình")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.orange.opacity(0.92))
                        .lineLimit(1)
                }
            } else if media.state.source == .youtubeChrome && media.chromeJSBlocked {
                HStack(spacing: 5) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.orange)
                    Text("Bật Chrome → View → Developer → Allow JS from Apple Events")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.orange.opacity(0.92))
                        .lineLimit(1)
                }
            }

            // True 60fps continuous sub-pixel Scrubber + live Timestamps (zero 1s jumping!)
            LiveProgressScrubberView(
                media: media,
                fillColor: media.state.hasActiveTrack ? media.artworkAccentColor : Color.white,
                idleTrackOpacity: 0.16,
                timestampOpacity: 0.46,
                barHeightIdle: 4.0,
                barHeightActive: 6.5,
                isActive: isVisible,
                onDragFractionChanged: { dragging, frac in
                    isDraggingScrubber = dragging
                    dragFraction = frac
                }
            )

            // Playback Controls + Cách 1 Lyrics Toggle Button
            HStack(spacing: 20) {
                // Subtle spacer balancing the Lyrics button on the right
                Color.clear.frame(width: 26, height: 26)
                Spacer()
                Button {
                    media.previousTrack()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.86))
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)

                Button {
                    media.togglePlayPause()
                } label: {
                    Image(systemName: media.state.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 36, height: 36)
                        .background(Color.white, in: Circle())
                }
                .buttonStyle(.plain)

                Button {
                    media.nextTrack()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.86))
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                Spacer()

                // Toggle Lyrics <-> TKB/Exam/Clock card (Cách 1)
                Button {
                    guard media.state.hasActiveTrack else { return }
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                        showLyricsCard.toggle()
                    }
                    if showLyricsCard {
                        lyrics.ensureLyrics(title: media.state.title, artist: media.state.subtitle, duration: media.state.duration)
                    }
                } label: {
                    Image(systemName: showLyricsCard ? "quote.bubble.fill" : "quote.bubble")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(
                            !media.state.hasActiveTrack
                                ? .white.opacity(0.24)
                                : (showLyricsCard ? Color.black : .white.opacity(0.78))
                        )
                        .frame(width: 26, height: 26)
                        .background(
                            showLyricsCard && media.state.hasActiveTrack
                                ? Color.white
                                : Color.white.opacity(media.state.hasActiveTrack ? 0.10 : 0.04),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .disabled(!media.state.hasActiveTrack)
                .help(showLyricsCard ? "Quay về TKB / Đồng hồ" : "Hiện lời bài hát")
            }
        }
    }

    @ViewBuilder
    private var albumArtwork: some View {
        ZStack {
            if media.artworkImage != nil {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [media.artworkAccentColor.opacity(0.32), Color.clear],
                            center: .center,
                            startRadius: 8,
                            endRadius: 34
                        )
                    )
                    .frame(width: 64, height: 64)
                    .allowsHitTesting(false)
            }

            if let img = media.artworkImage {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(Color.white.opacity(0.16), lineWidth: 0.7)
                    )
            } else {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.16, green: 0.17, blue: 0.24), Color(red: 0.08, green: 0.09, blue: 0.13)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 52, height: 52)
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.5))
                    )
            }
        }
        .frame(width: 52, height: 52)
    }

    private func sourceSymbol(_ src: MediaSource) -> String {
        switch src {
        case .spotify: return "dot.radiowaves.left.and.right"
        case .appleMusic: return "music.note"
        case .youtubeSafari, .youtubeChrome: return "play.fill"
        }
    }

    private func sourceForeground(_ src: MediaSource, active: Bool, selectable: Bool) -> Color {
        if !selectable { return .white.opacity(0.45) }
        if !active { return .white.opacity(0.55) }
        switch src {
        case .spotify: return Color(red: 0.18, green: 0.88, blue: 0.45)
        case .appleMusic: return Color(red: 1.0, green: 0.28, blue: 0.44)
        case .youtubeSafari, .youtubeChrome: return Color(red: 1.0, green: 0.35, blue: 0.32)
        }
    }

    private func sourceBackground(_ src: MediaSource, active: Bool) -> Color {
        if !active { return Color.white.opacity(0.06) }
        switch src {
        case .spotify: return Color(red: 0.12, green: 0.72, blue: 0.34).opacity(0.20)
        case .appleMusic: return Color(red: 0.98, green: 0.22, blue: 0.38).opacity(0.22)
        case .youtubeSafari, .youtubeChrome: return Color(red: 1.0, green: 0.23, blue: 0.20).opacity(0.20)
        }
    }

    private func nextExamGlanceCard(exam: ExamItem) -> some View {
        let urgency = exam.urgency()
        return Button(action: onTapExamCard) {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(exam.countdownText()) · \(exam.startTimeString)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(urgency.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(urgency.accentColor.opacity(0.18), in: Capsule())

                VStack(alignment: .leading, spacing: 3) {
                    Text("\(exam.examType) · \(exam.courseCode)")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Text(exam.courseName)
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                Divider()
                    .overlay(Color.white.opacity(0.10))

                Text(exam.glanceFooter.isEmpty ? "\(exam.shortDateString) · \(exam.timeRangeString)" : exam.glanceFooter)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.58))
                    .lineLimit(1)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [urgency.accentColor.opacity(0.14), Color.white.opacity(0.05)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: [urgency.accentColor.opacity(0.55), urgency.accentColor.opacity(0.18)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.9
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private func todayClassGlanceCard(glance: ExamStore.UpcomingClassGlance) -> some View {
        let cls = glance.session
        let tint: Color = glance.isOngoing
            ? Color.green
            : (glance.dayLabel == "Ngày mai" ? Color(red: 0.62, green: 0.56, blue: 1.0) : Color(red: 0.30, green: 0.68, blue: 1.0))

        return Button(action: onTapExamCard) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("\(glance.dayLabel) · \(cls.timeRangeString)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 3)
                        .background(tint.opacity(0.18), in: Capsule())
                        .lineLimit(1)

                    Spacer()

                    miniBatteryPill
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(cls.courseCode.isEmpty ? "TKB Hôm nay" : cls.courseCode)
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Text(cls.courseName)
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(2)
                }

                Spacer(minLength: 2)

                Divider()
                    .overlay(Color.white.opacity(0.12))

                HStack {
                    let footer = [cls.periodInfo, cls.room.isEmpty ? nil : "P.\(cls.room)"].compactMap { $0 }.joined(separator: " · ")
                    Text(footer.isEmpty ? "Lịch học cá nhân" : footer)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1)
                    Spacer()
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(glassCardBackground(tint: tint))
            .overlay(glassCardSpecularBorder(tint: tint))
        }
        .buttonStyle(.plain)
    }

    private var standByClockBatteryCard: some View {
        TimelineView(.everyMinute) { timeline in
            let now = timeline.date
            Button(action: onTapExamCard) {
                VStack(alignment: .leading, spacing: 6) {
                    // Top row: Vietnamese Date + Battery pill
                    HStack(alignment: .center) {
                        Text(Self.shortVietnameseDate(now))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.68))
                            .lineLimit(1)

                        Spacer()

                        miniBatteryPill
                    }

                    Spacer(minLength: 2)

                    // Big crisp StandBy-style Clock
                    Text(Self.clockTimeString(now))
                        .font(.system(size: 33, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(
                            LinearGradient(
                                colors: [.white, .white.opacity(0.82)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .lineLimit(1)

                    Spacer(minLength: 2)

                    // Battery status bar + subtle schedule status
                    HStack(spacing: 6) {
                        Circle()
                            .fill(batteryAccentColor)
                            .frame(width: 6, height: 6)

                        Text(battery.statusText)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.66))
                            .lineLimit(1)

                        Spacer(minLength: 0)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(glassCardBackground(tint: media.state.hasActiveTrack ? media.artworkAccentColor : Color.white))
                .overlay(glassCardSpecularBorder(tint: nil))
            }
            .buttonStyle(.plain)
        }
    }

    private var miniBatteryPill: some View {
        HStack(spacing: 3.5) {
            Image(systemName: batteryIconName)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(batteryAccentColor)
            Text("\(battery.percentage)%")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.88))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(Color.white.opacity(0.10), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.6))
    }

    private var batteryIconName: String {
        if battery.isCharging { return "battery.100power" }
        switch battery.percentage {
        case 85...100: return "battery.100"
        case 60..<85: return "battery.75"
        case 35..<60: return "battery.50"
        case 15..<35: return "battery.25"
        default: return "battery.0"
        }
    }

    private var batteryAccentColor: Color {
        if battery.isCharging || battery.isPluggedIn {
            return Color(red: 0.22, green: 0.90, blue: 0.48)
        }
        if battery.percentage <= 20 {
            return Color(red: 1.0, green: 0.30, blue: 0.26)
        }
        return Color(red: 0.42, green: 0.80, blue: 1.0)
    }

    private func glassCardBackground(tint: Color) -> some View {
        RoundedRectangle(cornerRadius: 15, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [
                        tint.opacity(0.12),
                        Color.white.opacity(0.06),
                        Color.white.opacity(0.03)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
    }

    private func glassCardSpecularBorder(tint: Color?) -> some View {
        RoundedRectangle(cornerRadius: 15, style: .continuous)
            .stroke(
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.32),
                        (tint ?? Color.white).opacity(0.14),
                        Color.white.opacity(0.06)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.85
            )
    }

    private static func clockTimeString(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt.string(from: date)
    }

    private static func shortVietnameseDate(_ date: Date) -> String {
        let weekday = Calendar.current.component(.weekday, from: date)
        let dayName: String
        switch weekday {
        case 1: dayName = "Chủ Nhật"
        case 2: dayName = "Thứ 2"
        case 3: dayName = "Thứ 3"
        case 4: dayName = "Thứ 4"
        case 5: dayName = "Thứ 5"
        case 6: dayName = "Thứ 6"
        default: dayName = "Thứ 7"
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "dd/MM"
        return "\(dayName), \(fmt.string(from: date))"
    }
}

/// Isolated, headerless, Equatable 120fps Lyrics panel for the Music tab right card:
/// Skips diffing completely on every 0.25s progress tick unless the active lyric line actually changes!
private struct CompactLyricsPanel: View {
    var media: MediaMonitor
    var lyrics: LyricsService
    let lines: [LyricLine]
    let isSynced: Bool
    let isLoading: Bool
    let isActive: Bool
    let isDraggingScrubber: Bool
    let dragFraction: Double
    let accentColor: Color
    let onSeekToSeconds: (Double) -> Void

    var body: some View {
        Group {
            if isLoading {
                VStack(spacing: 6) {
                    Spacer()
                    ProgressView().controlSize(.small).tint(.white)
                    Text("Đang tải lời...")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.55))
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if lines.isEmpty {
                VStack(spacing: 5) {
                    Spacer()
                    Image(systemName: "music.mic")
                        .font(.system(size: 16))
                        .foregroundStyle(.white.opacity(0.4))
                    Text("Chưa có lời cho bài này")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.62))
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SmoothLyricsView(
                    media: media,
                    lyrics: lyrics,
                    lines: lines,
                    fontSize: 11.5,
                    lineSpacing: 8,
                    horizontalPadding: 2,
                    isActive: isActive,
                    isDraggingScrubber: isDraggingScrubber,
                    dragFraction: dragFraction,
                    onSeekToSeconds: onSeekToSeconds
                )
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            accentColor.opacity(0.12),
                            Color.white.opacity(0.06),
                            Color.white.opacity(0.03)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.32),
                            accentColor.opacity(0.14),
                            Color.white.opacity(0.06)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.85
                )
        )
    }
}
