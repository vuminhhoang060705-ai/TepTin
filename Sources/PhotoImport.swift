import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// Ảnh / video nhận từ thư viện Ảnh, được chép ra một file tạm
struct PickedMedia: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try copy(received.file)
        }
        FileRepresentation(importedContentType: .image) { received in
            try copy(received.file)
        }
    }

    static func copy(_ src: URL) throws -> PickedMedia {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let dst = folder.appendingPathComponent(src.lastPathComponent)
        try fm.copyItem(at: src, to: dst)
        return PickedMedia(url: dst)
    }
}

extension FileStore {
    @MainActor
    func importPhotos(_ items: [PhotosPickerItem], into dir: URL) {
        guard !items.isEmpty else { return }
        busy = "Đang nhập \(items.count) mục từ Ảnh…"
        progress = 0
        UIApplication.shared.isIdleTimerDisabled = true
        Task { @MainActor in
            var urls: [URL] = []
            var failed = 0
            for (i, item) in items.enumerated() {
                if let media = try? await item.loadTransferable(type: PickedMedia.self) {
                    urls.append(media.url)
                } else {
                    failed += 1
                }
                self.progress = Double(i + 1) / Double(items.count)
            }
            self.busy = nil
            self.progress = nil
            UIApplication.shared.isIdleTimerDisabled = false
            if !urls.isEmpty { self.importFiles(urls, into: dir, move: true) }
            if failed > 0 {
                self.show("Không nhập được \(failed) mục (ảnh trên iCloud chưa tải về?)")
            }
        }
    }
}
