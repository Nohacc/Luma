import AppKit
import Foundation
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class ShelfStore {
    static let shared = ShelfStore()

    var items: [ShelfItem] = []
    var thumbnails: [UUID: NSImage] = [:]
    var loadingItemIDs: Set<UUID> = []
    var lastDropPulseAt: Date = .distantPast
    var isDropBoxPinnedOpen: Bool = false

    private init() {}

    func addFiles(_ urls: [URL]) {
        var added: [ShelfItem] = []
        for url in urls {
            if items.contains(where: { $0.url == url }) { continue }
            let item = ShelfItem(url: url)
            items.append(item)
            loadingItemIDs.insert(item.id)
            added.append(item)
        }
        guard !added.isEmpty else { return }
        lastDropPulseAt = Date()

        // Zero synchronous IconServices/FileManager XPC calls on MainActor -> 0ms hitch!
        for item in added {
            finishLoadingPreviewSmoothly(for: item)
        }
    }

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        thumbnails.removeValue(forKey: id)
        loadingItemIDs.remove(id)
        if items.isEmpty {
            isDropBoxPinnedOpen = false
        }
    }

    func clear() {
        items.removeAll()
        thumbnails.removeAll()
        loadingItemIDs.removeAll()
        isDropBoxPinnedOpen = false
    }

    func copyPathsToClipboard() {
        let paths = items.map { $0.url.path }.joined(separator: "\n")
        guard !paths.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(paths, forType: .string)
    }

    func shareViaAirDrop(items targetItems: [ShelfItem]? = nil, anchorView: NSView? = nil) {
        let urls = (targetItems ?? items).map { $0.url }
        guard !urls.isEmpty else { return }
        if let service = NSSharingService(named: .sendViaAirDrop) {
            if service.canPerform(withItems: urls) {
                service.perform(withItems: urls)
                return
            }
        }
        if let view = anchorView {
            let picker = NSSharingServicePicker(items: urls)
            picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        }
    }

    func thumbnail(for item: ShelfItem) -> NSImage? {
        thumbnails[item.id]
    }

    func isLoading(_ item: ShelfItem) -> Bool {
        loadingItemIDs.contains(item.id)
    }

    /// Instant crisp SF Symbol + tint color by file extension (0ms, zero LaunchServices stalls!)
    func symbolStyle(for item: ShelfItem) -> (symbol: String, color: Color) {
        let ext = item.url.pathExtension.lowercased()
        switch ext {
        case "ics":
            return ("calendar.badge.clock", Color(red: 1.0, green: 0.42, blue: 0.28))
        case "txt", "md", "rtf":
            return ("doc.text.fill", Color(red: 0.45, green: 0.72, blue: 1.0))
        case "pdf":
            return ("doc.richtext.fill", Color(red: 1.0, green: 0.30, blue: 0.28))
        case "zip", "rar", "7z", "tar", "gz":
            return ("doc.zipper", Color(red: 0.96, green: 0.74, blue: 0.24))
        case "png", "jpg", "jpeg", "webp", "heic", "gif", "tiff":
            return ("photo.fill", Color(red: 0.40, green: 0.85, blue: 0.65))
        case "mp4", "mov", "mkv", "avi":
            return ("film.fill", Color(red: 0.74, green: 0.48, blue: 1.0))
        case "mp3", "wav", "m4a", "flac":
            return ("music.note", Color(red: 1.0, green: 0.36, blue: 0.56))
        case "swift", "py", "js", "ts", "json", "html", "css", "java", "cpp", "c":
            return ("chevron.left.forwardslash.chevron.right", Color(red: 0.36, green: 0.82, blue: 0.96))
        case "doc", "docx":
            return ("doc.fill", Color(red: 0.24, green: 0.54, blue: 1.0))
        case "xls", "xlsx", "csv":
            return ("tablecells.fill", Color(red: 0.20, green: 0.80, blue: 0.46))
        case "ppt", "pptx", "key":
            return ("rectangle.on.rectangle.angled", Color(red: 1.0, green: 0.58, blue: 0.20))
        default:
            return ("doc.fill", Color.white.opacity(0.78))
        }
    }

    func dragPreviewImage(for item: ShelfItem) -> NSImage {
        if let thumb = thumbnails[item.id] {
            return thumb
        }
        let style = symbolStyle(for: item)
        let config = NSImage.SymbolConfiguration(pointSize: 32, weight: .semibold)
        if let sym = NSImage(systemSymbolName: style.symbol, accessibilityDescription: item.name)?.withSymbolConfiguration(config) {
            return sym
        }
        return NSImage(systemSymbolName: "doc.fill", accessibilityDescription: nil) ?? NSImage()
    }

    private func finishLoadingPreviewSmoothly(for item: ShelfItem) {
        let url = item.url
        let itemId = item.id
        let isImage = item.isImage

        Task.detached(priority: .userInitiated) {
            if isImage, let cgThumb = Self.makeFastThumbnail(url: url, maxPixelSize: 160) {
                try? await Task.sleep(for: .milliseconds(90))
                await MainActor.run {
                    let img = NSImage(cgImage: cgThumb, size: NSSize(width: cgThumb.width / 2, height: cgThumb.height / 2))
                    withAnimation(.easeOut(duration: 0.22)) {
                        ShelfStore.shared.thumbnails[itemId] = img
                        ShelfStore.shared.loadingItemIDs.remove(itemId)
                    }
                }
            } else {
                // Brief intentional smooth shimmer settle for non-image files (.txt, .ics, .pdf...)
                try? await Task.sleep(for: .milliseconds(220))
                await MainActor.run {
                    withAnimation(.easeOut(duration: 0.20)) {
                        _ = ShelfStore.shared.loadingItemIDs.remove(itemId)
                    }
                }
            }
        }
    }

    nonisolated private static func makeFastThumbnail(url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
