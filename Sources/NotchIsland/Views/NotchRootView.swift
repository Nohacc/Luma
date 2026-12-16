import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct NotchRootView: View {
    var vm: NotchViewModel
    var media: MediaMonitor
    var exams: ExamStore
    var battery: BatteryMonitor
    var shelf: ShelfStore
    var settings: AppSettings
    var onOpenSettings: () -> Void
    var onShowDropBox: () -> Void

    @Namespace private var tabNamespace

    var body: some View {
        // Synchronized with the GPU CAShapeLayer mask in NotchContainerNSView!
        ZStack(alignment: .top) {
            // Collapsed strip
            collapsedContent
                .frame(width: vm.collapsedWidth, height: vm.collapsedHeight)
                .opacity(vm.isExpanded ? 0 : 1)
                .allowsHitTesting(!vm.isExpanded)
                .animation(.easeOut(duration: vm.isExpanded ? 0.10 : 0.22), value: vm.isExpanded)

            // Expanded dashboard (smoothly fades & gently scales inside the GPU CABasicAnimation mask!)
            expandedContent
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
        }
        .onChange(of: media.state.hasActiveTrack) { _, hasTrack in
            NotchPanelController.shared.refreshAmbientTint(hasTrack ? media.artworkAccentColor : .white)
        }
    }

    // MARK: - Collapsed State

    private var collapsedContent: some View {
        let leftMode = MenuBarOverlapDetector.shared.leftWingMode
        return HStack(spacing: 0) {
            if media.state.hasActiveTrack && leftMode != .hidden {
                HStack(spacing: 6) {
                    miniAlbumThumb
                    if leftMode == .full && settings.showMediaVisualizer {
                        AudioWaveformView(
                            isPlaying: media.state.isPlaying,
                            barCount: 5,
                            maxHeight: 13,
                            barWidth: 2.0,
                            spacing: 2.0,
                            accentColor: media.artworkAccentColor
                        )
                    }
                }
                .padding(.leading, vm.hasPhysicalNotch ? 12 : 10)
                .frame(width: vm.collapsedLeftWingWidth, alignment: .leading)
                .transition(.opacity)
            }

            Spacer(minLength: vm.hasPhysicalNotch ? vm.physicalNotchWidth : 20)

            if let exam = exams.upcomingExams.first {
                let urgency = exam.urgency()
                Text(exam.compactPillText())
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(urgency.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(urgency.accentColor.opacity(0.16), in: Capsule())
                    .overlay(Capsule().stroke(urgency.accentColor.opacity(0.35), lineWidth: 0.6))
                    .lineLimit(1)
                    .padding(.trailing, vm.hasPhysicalNotch ? 14 : 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var miniAlbumThumb: some View {
        if let img = media.artworkImage {
            Image(nsImage: img)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 18, height: 18)
                .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color.purple.opacity(0.8), Color.blue.opacity(0.8)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 18, height: 18)
                .overlay(
                    Image(systemName: "music.note")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                )
        }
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

                HStack(spacing: 6) {
                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(width: 26, height: 24)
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
                            .frame(width: 26, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(vm.isPinned ? "Bỏ ghim Notch" : "Ghim mở Notch")
                }
            }
            .padding(.horizontal, 26)
            .frame(height: vm.hasPhysicalNotch ? min(vm.physicalNotchHeight, 32) : 28)

            // Native macOS-style sliding segmented tab bar
            HStack(spacing: 10) {
                if vm.selectedTab == .music {
                    Spacer(minLength: 0)
                }

                HStack(spacing: 3) {
                    ForEach(NotchTab.allCases) { tab in
                        let active = (vm.selectedTab == tab)
                        Button {
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                                vm.selectedTab = tab
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(tab.rawValue)
                                    .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                                if tab == .shelf && !shelf.items.isEmpty {
                                    Text("\(shelf.items.count)")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .padding(.horizontal, 4.5)
                                        .padding(.vertical, 0.5)
                                        .background(active ? Color.black.opacity(0.15) : Color.white.opacity(0.16), in: Capsule())
                                }
                            }
                            .foregroundStyle(active ? Color.black : Color.white.opacity(0.72))
                            .padding(.horizontal, 14)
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

                if vm.selectedTab == .exams || vm.selectedTab == .tkb {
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
                        .help("Nhập TKB hoặc Lịch thi từ file .ics")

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
                } else if vm.selectedTab == .shelf {
                    Button {
                        onShowDropBox()
                    } label: {
                        Label("Drop Box", systemImage: "rectangle.portrait.and.arrow.right")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4.5)
                            .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Mở hộp thả nổi Drop Box")
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 2)
            .padding(.bottom, 10)

            // Active Tab Content (smooth crossfade inside fixed frame)
            ZStack {
                switch vm.selectedTab {
                case .music:
                    MusicTabView(
                        media: media,
                        exams: exams,
                        battery: battery,
                        settings: settings,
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
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
        }
    }

    private func importICSFile() {
        vm.isModalOpen = true
        let panel = NSOpenPanel()
        panel.title = "Chọn file lịch thi (.ics)"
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
