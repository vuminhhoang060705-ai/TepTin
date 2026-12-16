import SwiftUI
import UIKit

struct FileItem: Identifiable, Hashable {
    let url: URL
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modified: Date
    let childCount: Int

    var id: URL { url }
    var ext: String { url.pathExtension.lowercased() }
    var isArchive: Bool { !isDirectory && ArchiveService.isArchive(url) }

    static let imageExts: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "bmp", "tif", "tiff"]
    static let videoExts: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "webm", "3gp"]
    static let audioExts: Set<String> = ["mp3", "m4a", "wav", "aac", "flac", "ogg", "aiff", "caf"]
    static let textExts: Set<String> = ["txt", "md", "json", "xml", "log", "csv", "html", "htm", "css", "js", "swift", "py", "yml", "yaml", "ini", "srt"]

    var wantsThumbnail: Bool {
        !isDirectory && (Self.imageExts.contains(ext) || Self.videoExts.contains(ext) || ext == "pdf")
    }

    var icon: String {
        if isDirectory { return "folder.fill" }
        if isArchive { return ext == "ipa" ? "apps.iphone" : "doc.zipper" }
        if Self.imageExts.contains(ext) { return "photo" }
        if Self.videoExts.contains(ext) { return "film" }
        if Self.audioExts.contains(ext) { return "music.note" }
        if ext == "pdf" { return "doc.richtext" }
        if ["doc", "docx", "pages", "rtf"].contains(ext) { return "doc.text.fill" }
        if ["xls", "xlsx", "numbers"].contains(ext) { return "tablecells" }
        if ["ppt", "pptx", "key"].contains(ext) { return "rectangle.on.rectangle" }
        if Self.textExts.contains(ext) { return "doc.text" }
        return "doc"
    }

    var tint: Color {
        if isDirectory { return .blue }
        if isArchive { return ext == "ipa" ? .indigo : .blue }
        if Self.imageExts.contains(ext) { return .green }
        if Self.videoExts.contains(ext) { return .purple }
        if Self.audioExts.contains(ext) { return .pink }
        if ext == "pdf" { return .red }
        if ["doc", "docx", "pages", "rtf"].contains(ext) { return .blue }
        if ["xls", "xlsx", "numbers"].contains(ext) { return .green }
        if ["ppt", "pptx", "key"].contains(ext) { return .orange }
        return .gray
    }

    var detail: String {
        let date = modified.formatted(date: .numeric, time: .shortened)
        if isDirectory { return "\(childCount) mục · \(date)" }
        return "\(FileStore.formatSize(size)) · \(date)"
    }
}

enum SortMode: String, CaseIterable, Identifiable {
    case name, date, size, kind
    var id: String { rawValue }
    var title: String {
        switch self {
        case .name: return "Tên"
        case .date: return "Ngày sửa"
        case .size: return "Dung lượng"
        case .kind: return "Loại"
        }
    }
    func less(_ a: FileItem, _ b: FileItem) -> Bool {
        if a.isDirectory != b.isDirectory { return a.isDirectory }
        switch self {
        case .name: return a.name.localizedStandardCompare(b.name) == .orderedAscending
        case .date: return a.modified > b.modified
        case .size: return a.size > b.size
        case .kind:
            if a.ext != b.ext { return a.ext < b.ext }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

final class FileStore: ObservableObject {
    let root: URL
    @Published var version = 0
    @Published var clipboard: [URL] = []
    @Published var clipboardIsCut = false
    @Published var toast: String?
    @Published var busy: String?
    @Published var progress: Double?
    @Published var passwordRequest: URL?
    @Published var passwordWasWrong = false
    @Published var canCancel = false

    private let fm = FileManager.default

    init() {
        root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        setlocale(LC_ALL, "en_US.UTF-8")
        cleanInbox()
    }

    static func formatSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    func refresh() { version += 1 }

    func show(_ message: String) {
        toast = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { [weak self] in
            if self?.toast == message { self?.toast = nil }
        }
    }

    // MARK: - Liệt kê

    func items(in dir: URL) -> [FileItem] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let urls = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        return urls.compactMap { url in
            let v = try? url.resourceValues(forKeys: Set(keys))
            let isDir = v?.isDirectory ?? false
            if isDir && url.lastPathComponent == "Inbox" && dir.standardizedFileURL == root.standardizedFileURL {
                let c = (try? fm.contentsOfDirectory(atPath: url.path))?.count ?? 0
                if c == 0 { return nil }
            }
            let count = isDir ? ((try? fm.contentsOfDirectory(atPath: url.path))?.filter { !$0.hasPrefix(".") }.count ?? 0) : 0
            return FileItem(url: url,
                            name: url.lastPathComponent,
                            isDirectory: isDir,
                            size: Int64(v?.fileSize ?? 0),
                            modified: v?.contentModificationDate ?? Date(),
                            childCount: count)
        }
    }

    func freeSpace() -> String? {
        guard let v = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let cap = v.volumeAvailableCapacityForImportantUsage else { return nil }
        return FileStore.formatSize(cap)
    }

    // MARK: - Tên không trùng

    func uniqueURL(_ url: URL, isDirectory: Bool) -> URL {
        if !fm.fileExists(atPath: url.path) { return url }
        let dir = url.deletingLastPathComponent()
        let ext = isDirectory ? "" : url.pathExtension
        let base = isDirectory ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        var i = 2
        while true {
            let name = ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            i += 1
        }
    }

    func isDirectory(_ url: URL) -> Bool {
        var d: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &d) && d.boolValue
    }

    // MARK: - Thao tác cơ bản

    func createFolder(named name: String, in dir: URL) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        guard !clean.isEmpty else { return }
        let url = uniqueURL(dir.appendingPathComponent(clean), isDirectory: true)
        do {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            refresh()
        } catch { show("Không tạo được thư mục: \(error.localizedDescription)") }
    }

    func rename(_ item: FileItem, to name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        guard !clean.isEmpty, clean != item.name else { return }
        let dst = item.url.deletingLastPathComponent().appendingPathComponent(clean)
        if fm.fileExists(atPath: dst.path) {
            show("Đã có mục tên \"\(clean)\"")
            return
        }
        do {
            try fm.moveItem(at: item.url, to: dst)
            refresh()
        } catch { show("Không đổi tên được: \(error.localizedDescription)") }
    }

    func delete(_ urls: [URL]) {
        var n = 0
        for u in urls {
            if (try? fm.removeItem(at: u)) != nil { n += 1 }
        }
        clipboard.removeAll { urls.contains($0) }
        refresh()
        show("Đã xoá \(n) mục")
    }

    func duplicate(_ url: URL) {
        let isDir = isDirectory(url)
        let dst = uniqueURL(url, isDirectory: isDir)
        do {
            try fm.copyItem(at: url, to: dst)
            refresh()
        } catch { show("Không nhân bản được: \(error.localizedDescription)") }
    }

    func setClipboard(_ urls: [URL], cut: Bool) {
        clipboard = urls
        clipboardIsCut = cut
        show(cut ? "Đã cắt \(urls.count) mục – mở thư mục đích rồi bấm Dán" : "Đã sao chép \(urls.count) mục – mở thư mục đích rồi bấm Dán")
    }

    func paste(into dir: URL) {
        let sources = clipboard
        let cut = clipboardIsCut
        let target = dir.standardizedFileURL
        runTask(cut ? "Đang di chuyển…" : "Đang sao chép…") { [fm] _ in
            var n = 0
            for src in sources {
                let s = src.standardizedFileURL
                if target.path == s.path || target.path.hasPrefix(s.path + "/") { continue }
                if cut && s.deletingLastPathComponent().path == target.path { continue }
                var d: ObjCBool = false
                guard fm.fileExists(atPath: s.path, isDirectory: &d) else { continue }
                let dst = self.uniqueURL(target.appendingPathComponent(s.lastPathComponent), isDirectory: d.boolValue)
                if cut { try fm.moveItem(at: s, to: dst) } else { try fm.copyItem(at: s, to: dst) }
                n += 1
            }
            return cut ? "Đã di chuyển \(n) mục" : "Đã dán \(n) mục"
        }
        if cut { clipboard = [] }
    }

    // MARK: - Nhập file

    func importFiles(_ urls: [URL], into dir: URL, move: Bool = false) {
        var n = 0
        for src in urls {
            let scoped = src.startAccessingSecurityScopedResource()
            defer { if scoped { src.stopAccessingSecurityScopedResource() } }
            let dst = uniqueURL(dir.appendingPathComponent(src.lastPathComponent), isDirectory: isDirectory(src))
            do {
                if move, (try? fm.moveItem(at: src, to: dst)) != nil {
                    n += 1
                    continue
                }
                try fm.copyItem(at: src, to: dst)
                n += 1
            } catch {
                show("Không nhập được \(src.lastPathComponent)")
            }
        }
        refresh()
        if n > 0 { show("Đã nhập \(n) mục") }
    }

    /// File được mở từ app khác (Chia sẻ → Quản Lý Tệp)
    func importExternal(_ url: URL) {
        guard url.isFileURL else { return }
        let inbox = root.appendingPathComponent("Inbox").standardizedFileURL.path
        let s = url.standardizedFileURL
        if s.path.hasPrefix(root.standardizedFileURL.path + "/") && !s.path.hasPrefix(inbox + "/") {
            refresh()   // file đã nằm trong app
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let dst = uniqueURL(root.appendingPathComponent(url.lastPathComponent), isDirectory: isDirectory(url))
        do {
            if s.path.hasPrefix(inbox + "/") {
                try fm.moveItem(at: s, to: dst)
            } else {
                try fm.copyItem(at: url, to: dst)
            }
            show("Đã nhận \(dst.lastPathComponent)")
        } catch {
            show("Không nhận được file: \(error.localizedDescription)")
        }
        cleanInbox()
        refresh()
    }

    private func cleanInbox() {
        let inbox = root.appendingPathComponent("Inbox")
        guard let list = try? fm.contentsOfDirectory(atPath: inbox.path) else { return }
        for name in list {
            let src = inbox.appendingPathComponent(name)
            let dst = uniqueURL(root.appendingPathComponent(name), isDirectory: isDirectory(src))
            try? fm.moveItem(at: src, to: dst)
        }
        try? fm.removeItem(at: inbox)
    }

    // MARK: - Nén / giải nén

    func extract(_ url: URL, password: String? = nil) {
        let parent = url.deletingLastPathComponent()
        let raw = ArchiveService.isRawCompressed(url)
        let base = ArchiveService.baseName(url)
        let dest = raw ? parent : uniqueURL(parent.appendingPathComponent(base), isDirectory: true)
        let rawName = raw ? uniqueURL(parent.appendingPathComponent(base), isDirectory: false).lastPathComponent : nil

        runTask("Đang giải nén \(url.lastPathComponent)…", cancellable: true, onError: { [weak self] error in
            guard let self else { return false }
            if !raw { try? self.fm.removeItem(at: dest) }
            switch error as? ArchiveError {
            case .needsPassword?:
                self.passwordWasWrong = false
                self.passwordRequest = url
                return true
            case .wrongPassword?:
                self.passwordWasWrong = true
                self.passwordRequest = url
                return true
            default:
                return false
            }
        }) { [weak self] report in
            let n = try ArchiveService.extract(url, to: dest, rawName: rawName, password: password, progress: report)
            if raw { return "Đã giải nén thành \(rawName ?? "")" }
            let finalURL = self?.flattenSingleFolder(dest, parent: parent) ?? dest
            return "Đã giải nén \(n) file vào thư mục \"\(finalURL.lastPathComponent)\""
        }
    }

    /// File nén chỉ chứa đúng một thư mục: đưa thư mục đó ra ngoài, tránh "Tên/Tên/…"
    private func flattenSingleFolder(_ dest: URL, parent: URL) -> URL {
        let names = ((try? fm.contentsOfDirectory(atPath: dest.path)) ?? []).filter { !$0.hasPrefix(".") }
        guard names.count == 1 else { return dest }
        let inner = dest.appendingPathComponent(names[0])
        guard isDirectory(inner) else { return dest }
        let temp = parent.appendingPathComponent(".tmp-\(UUID().uuidString)")
        do {
            try fm.moveItem(at: inner, to: temp)
            try fm.removeItem(at: dest)
            let target = uniqueURL(parent.appendingPathComponent(names[0]), isDirectory: true)
            try fm.moveItem(at: temp, to: target)
            return target
        } catch {
            if fm.fileExists(atPath: temp.path), !fm.fileExists(atPath: dest.path) {
                try? fm.moveItem(at: temp, to: dest)
            }
            return dest
        }
    }

    func compress(_ urls: [URL], in dir: URL, password: String? = nil) {
        guard !urls.isEmpty else { return }
        let name = urls.count == 1 ? urls[0].deletingPathExtension().lastPathComponent : "Luu tru"
        let out = uniqueURL(dir.appendingPathComponent(name + ".zip"), isDirectory: false)
        runTask("Đang nén…", cancellable: true, onError: { [weak self] _ in
            try? self?.fm.removeItem(at: out)
            return false
        }) { report in
            try ArchiveService.zip(urls, to: out, password: password, progress: report)
            let pw = password?.isEmpty == false
            return pw ? "Đã tạo \(out.lastPathComponent) (có mật khẩu)" : "Đã tạo \(out.lastPathComponent)"
        }
    }

    // MARK: - Chạy nền

    /// onError trả về true nếu đã tự xử lý lỗi (không cần hiện thông báo)
    private func runTask(_ title: String,
                         cancellable: Bool = false,
                         onError: ((Error) -> Bool)? = nil,
                         _ work: @escaping (@escaping (Double) -> Void) throws -> String) {
        busy = title
        progress = nil
        canCancel = cancellable
        ArchiveService.cancel.set(false)
        UIApplication.shared.isIdleTimerDisabled = true
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "TepTinWork") {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
        DispatchQueue.global(qos: .userInitiated).async {
            var lastSent = -1.0
            let report: (Double) -> Void = { p in
                if p - lastSent < 0.005 && p < 1 { return }
                lastSent = p
                DispatchQueue.main.async { self.progress = p }
            }
            let result = Result { try work(report) }
            DispatchQueue.main.async {
                self.busy = nil
                self.progress = nil
                self.canCancel = false
                UIApplication.shared.isIdleTimerDisabled = false
                switch result {
                case .success(let msg):
                    self.show(msg)
                case .failure(let error):
                    let handled = onError?(error) ?? false
                    if !handled { self.show(error.localizedDescription) }
                }
                self.refresh()
                if bgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTask)
                    bgTask = .invalid
                }
            }
        }
    }
}

extension FileStore {
    /// Huỷ việc giải nén / nén đang chạy
    func cancelTask() {
        ArchiveService.cancel.set(true)
        busy = "Đang huỷ…"
    }
}
