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
                Section("Tương tác Tai Thỏ") {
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

                    Toggle("Tự ẩn khi xem video / ứng dụng toàn màn hình", isOn: $settings.hideInFullscreen)
                    Toggle("Hiện icon trên thanh Dock & ⌘⌥⎋", isOn: $settings.showInDock)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Tránh đè chữ thanh trình đơn (Chrome, Safari...)")
                            Text(MenuBarOverlapDetector.shared.hasAccessibilityPermission
                                 ? "Đang đo chính xác từng pixel thanh trình đơn"
                                 : "Đang dùng nhận diện tự động · Cấp quyền Trợ năng để đo mọi ứng dụng")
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
                    Toggle("Hiện sóng nhạc & viền sáng khi phát nhạc", isOn: $settings.showMediaVisualizer)
                    Toggle("Hiện trạng thái chờ hai bên tai thỏ (Logo & % Pin)", isOn: $settings.showIdleAmbientWings)
                    Toggle("Hiện thanh Âm lượng & Độ sáng trên tai thỏ", isOn: $settings.enableNotchHUD)
                    if settings.enableNotchHUD {
                        HStack {
                            Toggle("Ẩn thanh Âm lượng & Độ sáng mặc định của macOS", isOn: $settings.replaceSystemHUD)
                            if settings.replaceSystemHUD && !SystemHUDMonitor.shared.isInterceptTapActive {
                                Button("Cấp quyền") {
                                    MenuBarOverlapDetector.shared.requestAccessibilityPermission()
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                    Toggle("Lưu bộ nhớ tạm & hiện thông báo khi sao chép", isOn: $settings.enableClipboardMonitor)
                    Toggle("Bắt YouTube trên Safari & Chrome", isOn: $settings.enableYouTubeMonitor)
                    Toggle("Hiện Hộp tệp nổi gần chuột khi kéo tệp", isOn: $settings.enableFloatingDropBox)
                    if settings.enableFloatingDropBox {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Giữ tệp bao lâu thì hiện Hộp tệp")
                                Spacer()
                                Text(String(format: "%.1f giây", settings.dropBoxHoldDelaySeconds))
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $settings.dropBoxHoldDelaySeconds, in: 0.4...2.5, step: 0.1)
                        }
                    }
                    HStack {
                        Text("Màn hình khóa Luma (3 giao diện & lời bài hát)")
                        Spacer()
                        Button("Mở thử") {
                            onClose()
                            LockScreenPanelController.shared.show()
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
                Button("Thoát Luma", role: .destructive) {
                    NSApp.terminate(nil)
                }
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
