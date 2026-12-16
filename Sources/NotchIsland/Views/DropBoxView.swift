import AppKit
import SwiftUI

struct DropBoxView: View {
    var shelf: ShelfStore
    var boxState: DropBoxState
    @State private var dropPulse = false

    var body: some View {
        VStack(spacing: 8) {
            // Top visual bar (interactive drag handle, Up to Notch, and × Close are native AppKit overlays above!)
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.55))

                    Text(shelf.items.isEmpty ? "Hộp tệp" : "Hộp tệp (\(shelf.items.count))")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                }
                .padding(.vertical, 3)

                Spacer()

                if !shelf.items.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.up.to.line")
                            .font(.system(size: 9, weight: .bold))
                        Text("Lên tai thỏ")
                            .font(.system(size: 9.5, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.84))
                    .frame(width: 76, height: 24)
                    .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.78))
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.09), in: Circle())
            }
            .frame(height: 24)

            // Middle content: Drop zone or draggable file cards
            if shelf.items.isEmpty {
                VStack(spacing: 5) {
                    Image(systemName: "arrow.down.doc.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(boxState.isDropTargeted ? Color.accentColor : .white.opacity(0.65))
                    Text("Thả tệp vào đây")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                    Text("Kéo tệp ra ứng dụng khác để gửi nhanh")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.white.opacity(0.48))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(boxState.isDropTargeted ? Color.accentColor.opacity(0.18) : Color.white.opacity(0.04))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(
                            style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])
                        )
                        .foregroundStyle(boxState.isDropTargeted ? Color.accentColor : Color.white.opacity(0.22))
                )
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(shelf.items) { item in
                            ShelfFileCard(item: item, shelf: shelf, exams: ExamStore.shared)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: .infinity)
            }

            // Bottom visual toolbar (AirDrop & Clear handled by native AppKit overlays!)
            HStack(spacing: 8) {
                Image(systemName: "airplayaudio")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(shelf.items.isEmpty ? .white.opacity(0.3) : .white.opacity(0.9))
                    .frame(width: 26, height: 26)
                    .background(Color.white.opacity(0.10), in: Circle())

                if shelf.items.contains(where: { $0.isICS }) {
                    Button {
                        for item in shelf.items where item.isICS {
                            _ = ExamStore.shared.importICS(from: item.url)
                        }
                        DropBoxPanelController.shared.hide(keepFiles: false)
                    } label: {
                        Text("Nhập .ics")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(Color.orange, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Text("Xóa hết")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(shelf.items.isEmpty ? .white.opacity(0.3) : .white.opacity(0.84))
                    .frame(width: 56, height: 24)
                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .frame(height: 26)
        }
        .padding(.horizontal, 12)
        .padding(.top, 9)
        .padding(.bottom, 10)
        .frame(width: 266, height: 192)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.08),
                            Color.black.opacity(0.08),
                            Color.black.opacity(0.16)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [
                            boxState.isDropTargeted ? Color.accentColor : (dropPulse ? Color.green.opacity(0.85) : Color.white.opacity(0.55)),
                            boxState.isDropTargeted ? Color.accentColor.opacity(0.7) : Color.white.opacity(0.20),
                            Color.white.opacity(0.10)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: (boxState.isDropTargeted || dropPulse) ? 1.8 : 1.1
                )
        )
        .scaleEffect(boxState.isDropTargeted ? 1.025 : (dropPulse ? 1.015 : 1.0))
        .animation(.spring(response: 0.24, dampingFraction: 0.78), value: boxState.isDropTargeted)
        .animation(.spring(response: 0.26, dampingFraction: 0.76), value: dropPulse)
        .onChange(of: shelf.items.count) { _, _ in
            DropBoxPanelController.shared.syncButtonStates()
        }
        .onChange(of: shelf.lastDropPulseAt) { _, _ in
            dropPulse = true
            Task {
                try? await Task.sleep(for: .milliseconds(260))
                dropPulse = false
            }
        }
    }
}
