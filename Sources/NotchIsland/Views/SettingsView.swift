import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SettingsWindowController {
    static let shared = SettingsWindowController()
    private var panel: NSPanel?

    private init() {}

    func show() {
        if let panel {
            NSApp.activate()
            panel.makeKeyAndOrderFront(nil)
            panel.orderFrontRegardless()
            return
        }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 460),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "Cài đặt Luma"
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.center()
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.contentView = FirstMouseHostingView(
            rootView: SettingsView(
                settings: AppSettings.shared,
                exams: ExamStore.shared,
                onClose: { [weak self] in self?.close() }
            )
        )
        self.panel = panel
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    func close() {
        panel?.orderOut(nil)
    }
}

struct SettingsView: View {
    @Bindable var settings: AppSettings
    var exams: ExamStore
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Tương tác Tai Thỏ (Hover)") {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Độ trễ mở khi rê chuột")
                            Spacer()
                            Text("\(Int(settings.hoverOpenDelayMs)) ms")
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $settings.hoverOpenDelayMs, in: 0...300, step: 10)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Độ trễ đóng khi rời chuột")
                            Spacer()
                            Text("\(Int(settings.hoverCloseDelayMs)) ms")
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $settings.hoverCloseDelayMs, in: 40...500, step: 10)
                    }

                    Toggle("Tự ẩn khi xem video / app toàn màn hình", isOn: $settings.hideInFullscreen)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Tránh đè chữ thanh Menu (Chrome, Safari...)")
                            Text(MenuBarOverlapDetector.shared.hasAccessibilityPermission
                                 ? "Đang đo chính xác từng pixel thanh Menu"
                                 : "Đang dùng nhận diện tự động · Cấp quyền Trợ năng để đo mọi app")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !MenuBarOverlapDetector.shared.hasAccessibilityPermission {
                            Button("Cấp quyền") {
                                MenuBarOverlapDetector.shared.requestAccessibilityPermission()
                            }
                        } else {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                }

                Section("Tính năng") {
                    Toggle("Hiện sóng nhạc Visualizer", isOn: $settings.showMediaVisualizer)
                    Toggle("Bắt YouTube trên Safari & Chrome", isOn: $settings.enableYouTubeMonitor)
                    Toggle("Hiện hộp thả nổi Drop Box gần chuột khi kéo file", isOn: $settings.enableFloatingDropBox)
                    if settings.enableFloatingDropBox {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Giữ file bao lâu thì hiện Drop Box")
                                Spacer()
                                Text(String(format: "%.1f giây", settings.dropBoxHoldDelaySeconds))
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $settings.dropBoxHoldDelaySeconds, in: 0.4...2.5, step: 0.1)
                        }
                    }
                }

                Section("Lịch Thi (.ics & Apple Calendar)") {
                    Toggle("Tự đồng bộ từ Apple Calendar", isOn: $settings.enableCalendarSync)
                    TextField("Từ khóa tên Calendar", text: $settings.calendarFilterKeyword)
                    HStack {
                        Button("Đồng bộ Apple Calendar ngay") {
                            exams.syncFromAppleCalendar()
                        }
                        Spacer()
                        Button("Xóa hết lịch thi", role: .destructive) {
                            exams.clearAll()
                        }
                    }
                    Text("Mẹo YouTube Safari: bật Safari → Cài đặt → Nhà phát triển → Cho phép JavaScript từ Sự kiện Apple để hiện thanh tiến trình.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("Đóng") {
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(width: 420, height: 460)
    }
}
