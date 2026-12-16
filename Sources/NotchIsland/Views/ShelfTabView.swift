import AppKit
import SwiftUI

struct ShelfTabView: View {
    var shelf: ShelfStore
    var exams: ExamStore
    var onShowDropBox: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            if shelf.items.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "tray.and.arrow.down")
                        .font(.system(size: 22))
                        .foregroundStyle(.white.opacity(0.45))
                    Text("Kéo giữ tệp bất kỳ để hiện Hộp tệp gần chuột")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.86))
                    Text("Hoặc thả trực tiếp vào tai thỏ để giữ tạm & gửi AirDrop.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.48))
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                        .foregroundStyle(Color.white.opacity(0.14))
                )
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(shelf.items) { item in
                            ShelfFileCard(item: item, shelf: shelf, exams: exams)
                        }
                    }
                    .padding(.vertical, 2)
                }

                // Bottom action bar
                HStack(spacing: 8) {
                    Button {
                        shelf.shareViaAirDrop()
                    } label: {
                        Label("AirDrop (\(shelf.items.count))", systemImage: "airplayaudio")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        shelf.copyPathsToClipboard()
                    } label: {
                        Label("Chép đường dẫn", systemImage: "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.8))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        DropBoxPanelController.shared.hide(keepFiles: false)
                    } label: {
                        Text("Xóa hết")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.65))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ShelfFileCard: View {
    let item: ShelfItem
    var shelf: ShelfStore
    var exams: ExamStore
    @State private var isHovering = false
    @State private var didAppear = false
    @State private var shimmerPhase: CGFloat = -1.0

    var body: some View {
        let style = shelf.symbolStyle(for: item)
        let isLoading = shelf.isLoading(item)
        let isSelected = (shelf.selectedItemID == item.id)
        let metaText = shelf.metaSubtitle(for: item)

        ZStack(alignment: .top) {
            ZStack {
                VStack(spacing: 4) {
                    ZStack {
                        if let thumb = shelf.thumbnail(for: item) {
                            Image(nsImage: thumb)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 44, height: 34)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .transition(.opacity.combined(with: .scale(scale: 0.92)))
                        } else {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(style.color.opacity(0.16))
                                .frame(width: 40, height: 34)
                                .overlay(
                                    Image(systemName: style.symbol)
                                        .font(.system(size: 17, weight: .semibold))
                                        .foregroundStyle(style.color)
                                )
                        }
                    }
                    .frame(height: 34)

                    Text(item.name)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.90))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(metaText ?? " ")
                        .font(.system(size: 8.5, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.54))
                        .lineLimit(1)
                        .opacity(metaText == nil ? 0 : 1)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 7)
                .frame(width: 104, height: 86)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color.white.opacity(isSelected ? 0.16 : (isHovering ? 0.12 : 0.06)))
                )
                .overlay {
                    // Subtle silky shimmer sweep while file is settling/loading preview
                    if isLoading {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.clear,
                                        style.color.opacity(0.22),
                                        Color.white.opacity(0.22),
                                        Color.clear
                                    ],
                                    startPoint: UnitPoint(x: shimmerPhase, y: 0),
                                    endPoint: UnitPoint(x: shimmerPhase + 0.85, y: 1)
                                )
                            )
                            .allowsHitTesting(false)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(
                            isSelected
                                ? Color.cyan.opacity(0.75)
                                : (isLoading ? style.color.opacity(0.45) : Color.white.opacity(isHovering ? 0.28 : 0.10)),
                            lineWidth: isSelected ? 1.2 : (isLoading ? 1.0 : 0.7)
                        )
                )

                // Native AppKit NSDraggingSource overlay: drag >= 3.5px drags file out;
                // single-click selects for Spacebar Quick Look; double-click opens Quick Look directly!
                NativeFileDragView(
                    url: item.url,
                    previewImage: shelf.dragPreviewImage(for: item),
                    onSingleClick: {
                        shelf.selectedItemID = item.id
                    },
                    onDoubleClick: {
                        shelf.selectedItemID = item.id
                        QuickLookPreviewController.shared.togglePreview(for: item)
                    },
                    onDragSucceeded: {
                        Task { @MainActor in
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                                shelf.remove(id: item.id)
                            }
                            if shelf.items.isEmpty {
                                DropBoxPanelController.shared.hide(keepFiles: false)
                            }
                        }
                    }
                )
                .frame(width: 104, height: 86)
            }
            .scaleEffect(didAppear ? 1.0 : 0.78)
            .opacity(didAppear ? 1.0 : 0.0)

            if isHovering {
                HStack {
                    Button {
                        shelf.selectedItemID = item.id
                        QuickLookPreviewController.shared.togglePreview(for: item)
                    } label: {
                        Image(systemName: "eye.circle.fill")
                            .font(.system(size: 14.5))
                            .foregroundStyle(.white.opacity(0.92))
                            .background(Circle().fill(Color.black.opacity(0.82)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Xem nhanh (Space)")
                    .offset(x: -4, y: -4)

                    Spacer()

                    Button {
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
                            shelf.remove(id: item.id)
                        }
                        if shelf.items.isEmpty {
                            DropBoxPanelController.shared.hide(keepFiles: false)
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14.5))
                            .foregroundStyle(.white.opacity(0.86))
                            .background(Circle().fill(Color.black.opacity(0.82)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Xóa khỏi khay")
                    .offset(x: 4, y: -4)
                }
                .frame(width: 104)
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
                didAppear = true
            }
            withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: false)) {
                shimmerPhase = 1.4
            }
        }
        .onHover { hovering in
            isHovering = hovering
            if hovering {
                shelf.hoveredItemID = item.id
            } else if shelf.hoveredItemID == item.id {
                shelf.hoveredItemID = nil
            }
        }
        .contextMenu {
            Button("Xem nhanh (Space)") {
                shelf.selectedItemID = item.id
                QuickLookPreviewController.shared.togglePreview(for: item)
            }
            if item.isICS {
                Button("Nhập vào TKB / Lịch thi") {
                    _ = exams.importICS(from: item.url)
                }
            }
            Button("Gửi qua AirDrop") {
                shelf.shareViaAirDrop(items: [item])
            }
            Button("Hiện trong Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([item.url])
            }
            Divider()
            Button("Xóa khỏi khay", role: .destructive) {
                shelf.remove(id: item.id)
            }
        }
    }
}
