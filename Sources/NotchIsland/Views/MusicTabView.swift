import AppKit
import SwiftUI

struct MusicTabView: View {
    var media: MediaMonitor
    var exams: ExamStore
    var battery: BatteryMonitor
    var settings: AppSettings
    var onTapExamCard: () -> Void

    @State private var isHoveringScrubber = false
    @State private var isDraggingScrubber = false
    @State private var dragFraction: Double = 0
    @Namespace private var sourceNamespace

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            mediaColumn
                .frame(maxWidth: .infinity, alignment: .leading)

            // Priority: Upcoming Exam -> Today/Tomorrow's Class (TKB) -> StandBy Clock & Battery Glass Card
            Group {
                if let upcoming = exams.upcomingExams.first {
                    nextExamGlanceCard(exam: upcoming)
                } else if let glance = exams.nextClassGlance {
                    todayClassGlanceCard(glance: glance)
                } else {
                    standByClockBatteryCard
                }
            }
            .frame(width: 214)
        }
        .frame(maxHeight: .infinity)
    }

    private var mediaColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Top row: Album Artwork + Track Info + Apple-style Compact 6-bar Equalizer
            HStack(alignment: .center, spacing: 11) {
                albumArtwork
                    .id(media.state.source.rawValue + (media.state.artworkURL ?? ""))
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))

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
                    .id(media.state.source.rawValue + media.state.title)
                    .transition(.opacity.combined(with: .offset(y: 4)))

                    // Source switcher pills (dimmed & disabled when source has no active video/track)
                    HStack(spacing: 5) {
                        ForEach(media.availableSources) { src in
                            let selectable = media.isSourceSelectable(src)
                            let isSelected = selectable && (
                                (media.state.hasActiveTrack && media.state.source == src)
                                || (!media.state.hasActiveTrack && media.preferredSource == src)
                            )
                            Button {
                                media.selectSource(src)
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: src == .spotify ? "dot.radiowaves.left.and.right" : "play.fill")
                                        .font(.system(size: 8.5, weight: .bold))
                                    Text(media.displayLabel(for: src))
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(sourceForeground(src, active: isSelected, selectable: selectable))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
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
                        isPlaying: media.state.isPlaying,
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

            // Silky-smooth draggable Scrubber + live Timestamps
            VStack(spacing: 4) {
                let displayedFraction = isDraggingScrubber ? dragFraction : media.state.progress
                let displayedPosition = isDraggingScrubber ? (dragFraction * media.state.duration) : media.state.position
                let activeBarHeight: CGFloat = (isHoveringScrubber || isDraggingScrubber) ? 6.5 : 4.0
                let thumbSize: CGFloat = isDraggingScrubber ? 13 : (isHoveringScrubber ? 11 : 8)

                GeometryReader { geo in
                    let w = max(1, geo.size.width)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(isHoveringScrubber || isDraggingScrubber ? 0.24 : 0.16))
                            .frame(height: activeBarHeight)

                        Capsule()
                            .fill(media.state.hasActiveTrack ? media.artworkAccentColor : Color.white)
                            .frame(width: max(0, w * displayedFraction), height: activeBarHeight)

                        Circle()
                            .fill(Color.white)
                            .shadow(color: Color.black.opacity(0.4), radius: 3, y: 1)
                            .frame(width: thumbSize, height: thumbSize)
                            .offset(x: max(0, min(w - thumbSize, w * displayedFraction - thumbSize / 2)))

                        // Native AppKit non-modal drag tracker so scrubbing glides smoothly at 60fps
                        NativeScrubberOverlay(
                            isEnabled: media.state.hasActiveTrack && media.state.duration > 0,
                            onHoverChanged: { hovering in
                                withAnimation(.easeOut(duration: 0.15)) {
                                    isHoveringScrubber = hovering
                                }
                            },
                            onScrubStart: { frac in
                                isDraggingScrubber = true
                                media.isScrubbing = true
                                dragFraction = frac
                            },
                            onScrubChange: { frac in
                                dragFraction = frac
                            },
                            onScrubEnd: { frac in
                                dragFraction = frac
                                media.seek(to: frac)
                                isDraggingScrubber = false
                                media.isScrubbing = false
                            }
                        )
                    }
                    .frame(height: 18)
                    .animation(.easeOut(duration: 0.14), value: activeBarHeight)
                    .animation(.easeOut(duration: 0.14), value: thumbSize)
                    .animation(isDraggingScrubber ? nil : .linear(duration: 0.24), value: displayedFraction)
                }
                .frame(height: 18)

                HStack {
                    Text(MediaState.formatTime(displayedPosition))
                        .foregroundStyle(isDraggingScrubber ? .white : .white.opacity(0.46))
                    Spacer()
                    Text(MediaState.formatTime(media.state.duration))
                        .foregroundStyle(.white.opacity(0.46))
                }
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
            }

            // Playback Controls
            HStack(spacing: 24) {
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
            }
        }
    }

    @ViewBuilder
    private var albumArtwork: some View {
        ZStack {
            if media.artworkImage != nil {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(media.artworkAccentColor.opacity(0.28))
                    .frame(width: 52, height: 52)
                    .blur(radius: 10)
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
    }

    private func sourceForeground(_ src: MediaSource, active: Bool, selectable: Bool) -> Color {
        if !selectable { return .white.opacity(0.45) }
        if !active { return .white.opacity(0.55) }
        switch src {
        case .spotify: return Color(red: 0.18, green: 0.88, blue: 0.45)
        case .youtubeSafari, .youtubeChrome: return Color(red: 1.0, green: 0.35, blue: 0.32)
        }
    }

    private func sourceBackground(_ src: MediaSource, active: Bool) -> Color {
        if !active { return Color.white.opacity(0.06) }
        switch src {
        case .spotify: return Color(red: 0.12, green: 0.72, blue: 0.34).opacity(0.20)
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
