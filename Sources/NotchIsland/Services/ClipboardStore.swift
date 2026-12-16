import AppKit
import Foundation
import Observation
import SwiftUI

struct ClipboardEntry: Identifiable, Codable, Equatable {
    enum Kind: String, Codable {
        case text
        case link
        case image
    }

    let id: UUID
    let kind: Kind
    let text: String
    let copiedAt: Date
    var isPinned: Bool
    var imageFilePath: String?

    var singleLinePreview: String {
        if kind == .image {
            return text.isEmpty ? "Ảnh chụp màn hình" : text
        }
        return text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var shortTimeString: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt.string(from: copiedAt)
    }
}

struct ClipboardToastInfo: Equatable {
    let preview: String
    let todayCount: Int
    let isImage: Bool
}

@MainActor
@Observable
final class ClipboardStore {
    static let shared = ClipboardStore()

    var entries: [ClipboardEntry] = []
    var activeToast: ClipboardToastInfo? = nil
    var lastCopiedEntryID: UUID? = nil

    private var pollTimer: Timer?
    private var toastTimer: Timer?
    private var lastChangeCount: Int = NSPasteboard.general.changeCount
    private var ignoreNextChangeCount: Int? = nil
    private var imageCache: [UUID: NSImage] = [:]

    private let storageURL: URL
    private let imagesDirURL: URL
    private let maxEntries = 45

    private init() {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Luma", isDirectory: true)
        let imgDir = dir.appendingPathComponent("ClipboardImages", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: imgDir, withIntermediateDirectories: true)

        self.storageURL = dir.appendingPathComponent("clipboard.json")
        self.imagesDirURL = imgDir
        loadFromDisk()
    }

    func start() {
        lastChangeCount = NSPasteboard.general.changeCount
        guard pollTimer == nil else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkPasteboard()
            }
        }
    }

    var todayCount: Int {
        let cal = Calendar.current
        return entries.filter { cal.isDateInToday($0.copiedAt) }.count
    }

    func filteredEntries(query: String) -> [ClipboardEntry] {
        let sorted = entries.sorted { a, b in
            if a.isPinned != b.isPinned { return a.isPinned }
            return a.copiedAt > b.copiedAt
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return sorted }
        return sorted.filter { $0.text.lowercased().contains(q) }
    }

    func thumbnail(for entry: ClipboardEntry) -> NSImage? {
        if let cached = imageCache[entry.id] { return cached }
        guard let path = entry.imageFilePath,
              let img = NSImage(contentsOfFile: path) else { return nil }
        imageCache[entry.id] = img
        return img
    }

    func copyBackToPasteboard(_ entry: ClipboardEntry) {
        let pb = NSPasteboard.general
        pb.clearContents()
        if entry.kind == .image, let img = thumbnail(for: entry) {
            pb.writeObjects([img])
        } else {
            pb.setString(entry.text, forType: .string)
        }
        ignoreNextChangeCount = pb.changeCount
        lastChangeCount = pb.changeCount
        lastCopiedEntryID = entry.id

        Task {
            try? await Task.sleep(for: .milliseconds(1200))
            if self.lastCopiedEntryID == entry.id {
                self.lastCopiedEntryID = nil
            }
        }
    }

    func togglePin(_ entry: ClipboardEntry) {
        guard let idx = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[idx].isPinned.toggle()
        saveToDisk()
    }

    func remove(id: UUID) {
        if let item = entries.first(where: { $0.id == id }), let path = item.imageFilePath {
            try? FileManager.default.removeItem(atPath: path)
        }
        imageCache.removeValue(forKey: id)
        entries.removeAll { $0.id == id }
        saveToDisk()
    }

    func clearUnpinned() {
        let toRemove = entries.filter { !$0.isPinned }
        for item in toRemove {
            if let path = item.imageFilePath {
                try? FileManager.default.removeItem(atPath: path)
            }
            imageCache.removeValue(forKey: item.id)
        }
        entries.removeAll { !$0.isPinned }
        saveToDisk()
    }

    func dismissToastImmediately() {
        toastTimer?.invalidate()
        toastTimer = nil
        if activeToast != nil {
            activeToast = nil
            NotchPanelController.shared.refreshNotchShape(animated: true)
        }
    }

    private func checkPasteboard() {
        guard AppSettings.shared.enableClipboardMonitor else { return }
        let pb = NSPasteboard.general
        let current = pb.changeCount
        guard current != lastChangeCount else { return }
        lastChangeCount = current

        if let ignored = ignoreNextChangeCount, ignored == current {
            ignoreNextChangeCount = nil
            return
        }

        // Skip password manager concealed items (1Password, Keychain, Bitwarden, etc.)
        if let types = pb.types {
            if types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) ||
               types.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType")) {
                return
            }
        }

        // 1. Check copied text / URL first (if non-empty)
        if let str = pb.string(forType: .string) {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let isLink = trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
                addTextEntry(trimmed, kind: isLink ? .link : .text)
                return
            }
        }

        // 2. Check copied image / screenshot
        if let img = NSImage(pasteboard: pb) {
            addImageEntry(img)
        }
    }

    private func addTextEntry(_ text: String, kind: ClipboardEntry.Kind) {
        // Deduplicate if identical text already exists -> bump to top
        var wasPinned = false
        if let existingIdx = entries.firstIndex(where: { $0.kind != .image && $0.text == text }) {
            wasPinned = entries[existingIdx].isPinned
            entries.remove(at: existingIdx)
        }

        let entry = ClipboardEntry(
            id: UUID(),
            kind: kind,
            text: text,
            copiedAt: Date(),
            isPinned: wasPinned,
            imageFilePath: nil
        )
        entries.insert(entry, at: 0)
        trimExcessEntries()
        saveToDisk()
        presentToast(preview: entry.singleLinePreview, isImage: false)
    }

    private func addImageEntry(_ image: NSImage) {
        let id = UUID()
        let sizeDesc = "Ảnh · \(Int(image.size.width))×\(Int(image.size.height))"
        let fileURL = imagesDirURL.appendingPathComponent("\(id.uuidString).png")

        if let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: fileURL, options: .atomic)
        }

        imageCache[id] = image
        let entry = ClipboardEntry(
            id: id,
            kind: .image,
            text: sizeDesc,
            copiedAt: Date(),
            isPinned: false,
            imageFilePath: fileURL.path
        )
        entries.insert(entry, at: 0)
        trimExcessEntries()
        saveToDisk()
        presentToast(preview: sizeDesc, isImage: true)
    }

    private func presentToast(preview: String, isImage: Bool) {
        // Only pop the sleek Notch toast when collapsed and not hidden in fullscreen / Lock Screen
        guard !NotchPanelController.shared.vm.isExpanded,
              !NotchPanelController.shared.vm.isHiddenForFullscreen,
              !LockScreenPanelController.shared.isVisible,
              SystemHUDMonitor.shared.activeHUD == nil else { return }

        let wasNil = (activeToast == nil)
        activeToast = ClipboardToastInfo(preview: preview, todayCount: max(1, todayCount), isImage: isImage)
        if wasNil {
            NotchPanelController.shared.refreshNotchShape(animated: true)
        }

        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: 2.1, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.activeToast = nil
                NotchPanelController.shared.refreshNotchShape(animated: true)
            }
        }
    }

    private func trimExcessEntries() {
        while entries.count > maxEntries {
            if let dropIdx = entries.lastIndex(where: { !$0.isPinned }) {
                let removed = entries.remove(at: dropIdx)
                if let path = removed.imageFilePath {
                    try? FileManager.default.removeItem(atPath: path)
                }
                imageCache.removeValue(forKey: removed.id)
            } else {
                break
            }
        }
    }

    private func saveToDisk() {
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }

    private func loadFromDisk() {
        if let data = try? Data(contentsOf: storageURL),
           let decoded = try? JSONDecoder().decode([ClipboardEntry].self, from: data) {
            entries = decoded
        }
    }
}
