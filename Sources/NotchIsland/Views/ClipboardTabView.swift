import SwiftUI

struct ClipboardTabView: View {
    var store: ClipboardStore
    @State private var searchQuery: String = ""

    var body: some View {
        VStack(spacing: 8) {
            // Compact search bar + Clear button
            HStack(spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))

                    TextField("Tìm trong bộ nhớ tạm...", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(.white)
                        .onTapGesture {
                            NotchPanelController.shared.focusForTextInput()
                        }

                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.white.opacity(0.12), lineWidth: 0.6)
                )

                if !store.entries.isEmpty {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            store.clearUnpinned()
                        }
                    } label: {
                        Text("Xóa hết")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.72))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Xóa các mục chưa ghim")
                }
            }

            let items = store.filteredEntries(query: searchQuery)
            if items.isEmpty {
                VStack(spacing: 5) {
                    Spacer()
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 20))
                        .foregroundStyle(.white.opacity(0.42))
                    Text(store.entries.isEmpty ? "Chưa có mục nào được sao chép" : "Không tìm thấy kết quả phù hợp")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.84))
                    Text("Mọi văn bản, đường dẫn hoặc ảnh bạn ⌘C sẽ tự động lưu tại đây.")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.48))
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 5) {
                        ForEach(items) { entry in
                            clipboardRow(entry)
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func clipboardRow(_ entry: ClipboardEntry) -> some View {
        let justCopied = (store.lastCopiedEntryID == entry.id)

        return HStack(spacing: 9) {
            // Left icon or image thumbnail
            if entry.kind == .image, let img = store.thumbnail(for: entry) {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 28, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill((entry.kind == .link ? Color.cyan : Color.purple).opacity(0.18))
                    .frame(width: 26, height: 22)
                    .overlay(
                        Image(systemName: entry.kind == .link ? "link" : "doc.text.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(entry.kind == .link ? Color.cyan : Color(red: 0.78, green: 0.62, blue: 1.0))
                    )
            }

            Button {
                store.copyBackToPasteboard(entry)
            } label: {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(entry.singleLinePreview)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(justCopied ? "Đã sao chép lại!" : entry.shortTimeString)
                        .font(.system(size: 9.5, weight: justCopied ? .semibold : .regular))
                        .foregroundStyle(justCopied ? Color.green : .white.opacity(0.45))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 4) {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        store.togglePin(entry)
                    }
                } label: {
                    Image(systemName: entry.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(entry.isPinned ? Color.orange : .white.opacity(0.42))
                        .frame(width: 20, height: 20)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(entry.isPinned ? "Bỏ ghim" : "Ghim mục này")

                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        store.remove(id: entry.id)
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.42))
                        .frame(width: 20, height: 20)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Xóa")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(justCopied ? Color.green.opacity(0.14) : Color.white.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(justCopied ? Color.green.opacity(0.42) : Color.white.opacity(0.08), lineWidth: 0.6)
        )
    }
}
