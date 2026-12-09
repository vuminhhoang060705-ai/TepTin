import SwiftUI
import UniformTypeIdentifiers
import ImageIO

// MARK: - Thùng rác

struct TrashInfo: Codable {
    let originalPath: String
    let deletedAt: Date
}

struct TrashEntry: Identifiable {
    let id: URL          // thư mục chứa trong Thùng rác
    let item: URL
    let name: String
    let originalPath: String
    let deletedAt: Date
    let isDirectory: Bool
}

extension FileStore {
    var trashDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Trash", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func moveToTrash(_ urls: [URL]) {
        let fm = FileManager.default
        let rootPath = root.standardizedFileURL.path
        var n = 0
        for u in urls {
            let box = trashDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try fm.createDirectory(at: box, withIntermediateDirectories: true)
                var rel = u.standardizedFileURL.path
                if rel.hasPrefix(rootPath + "/") { rel = String(rel.dropFirst(rootPath.count + 1)) }
                let info = TrashInfo(originalPath: rel, deletedAt: Date())
                try JSONEncoder().encode(info).write(to: box.appendingPathComponent(".info.json"))
                try fm.moveItem(at: u, to: box.appendingPathComponent(u.lastPathComponent))
                n += 1
            } catch {
                try? fm.removeItem(at: box)
            }
        }
        clipboard.removeAll { urls.contains($0) }
        refresh()
        show("Đã chuyển \(n) mục vào Thùng rác")
    }

    func trashEntries() -> [TrashEntry] {
        let fm = FileManager.default
        let boxes = (try? fm.contentsOfDirectory(at: trashDir, includingPropertiesForKeys: nil)) ?? []
        var result: [TrashEntry] = []
        for box in boxes {
            let names = ((try? fm.contentsOfDirectory(atPath: box.path)) ?? []).filter { $0 != ".info.json" }
            guard let name = names.first else {
                try? fm.removeItem(at: box)
                continue
            }
            let item = box.appendingPathComponent(name)
            var info = TrashInfo(originalPath: name, deletedAt: Date())
            if let d = try? Data(contentsOf: box.appendingPathComponent(".info.json")),
               let i = try? JSONDecoder().decode(TrashInfo.self, from: d) {
                info = i
            }
            result.append(TrashEntry(id: box, item: item, name: name,
                                     originalPath: info.originalPath,
                                     deletedAt: info.deletedAt,
                                     isDirectory: isDirectory(item)))
        }
        return result.sorted { $0.deletedAt > $1.deletedAt }
    }

    func restore(_ entries: [TrashEntry]) {
        let fm = FileManager.default
        var n = 0
        for e in entries {
            let original = root.appendingPathComponent(e.originalPath)
            let parent = original.deletingLastPathComponent()
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let dst = uniqueURL(original, isDirectory: e.isDirectory)
            if (try? fm.moveItem(at: e.item, to: dst)) != nil {
                try? fm.removeItem(at: e.id)
                n += 1
            }
        }
        refresh()
        show("Đã khôi phục \(n) mục")
    }

    func deleteForever(_ entries: [TrashEntry]) {
        for e in entries { try? FileManager.default.removeItem(at: e.id) }
        refresh()
    }

    /// Tự xoá mục ở Thùng rác quá 30 ngày
    func purgeOldTrash() {
        let limit = Date().addingTimeInterval(-30 * 24 * 3600)
        deleteForever(trashEntries().filter { $0.deletedAt < limit })
    }

    // MARK: Tạo file văn bản

    func createTextFile(named name: String, in dir: URL) -> URL? {
        var clean = name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        if clean.isEmpty { clean = "Ghi chu" }
        if (clean as NSString).pathExtension.isEmpty { clean += ".txt" }
        let url = uniqueURL(dir.appendingPathComponent(clean), isDirectory: false)
        guard FileManager.default.createFile(atPath: url.path, contents: Data()) else {
            show("Không tạo được file")
            return nil
        }
        refresh()
        return url
    }

    // MARK: Tìm kiếm trong mọi thư mục con

    static func deepSearch(in dir: URL, query: String, limit: Int = 500) -> [(FileItem, String)] {
        let fm = FileManager.default
        guard let e = fm.enumerator(atPath: dir.path) else { return [] }
        var result: [(FileItem, String)] = []
        while let rel = e.nextObject() as? String {
            let name = (rel as NSString).lastPathComponent
            if name.hasPrefix(".") {
                e.skipDescendants()
                continue
            }
            guard name.localizedCaseInsensitiveContains(query) else { continue }
            let url = dir.appendingPathComponent(rel)
            let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
            let isDir = v?.isDirectory ?? false
            let count = isDir ? ((try? fm.contentsOfDirectory(atPath: url.path))?.filter { !$0.hasPrefix(".") }.count ?? 0) : 0
            let item = FileItem(url: url, name: name, isDirectory: isDir,
                                size: Int64(v?.fileSize ?? 0),
                                modified: v?.contentModificationDate ?? Date(),
                                childCount: count)
            let folder = (rel as NSString).deletingLastPathComponent
            result.append((item, folder.isEmpty ? "Trong thư mục này" : "Trong: \(folder)"))
            if result.count >= limit { break }
        }
        return result
    }

    static let editableExts: Set<String> = PDFExporter.textExts.union(PDFExporter.htmlExts).union(["plist", "sh", "conf", "env", "tsv"])

    static func isEditableText(_ url: URL) -> Bool {
        editableExts.contains(url.pathExtension.lowercased())
    }
}

// MARK: - Màn hình Thùng rác

struct TrashView: View {
    @EnvironmentObject var store: FileStore
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [TrashEntry] = []
    @State private var confirmEmpty = false

    var body: some View {
        NavigationStack {
            List {
                if entries.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "trash").font(.system(size: 44)).foregroundStyle(.secondary)
                        Text("Thùng rác trống").font(.headline)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                    .listRowSeparator(.hidden)
                }
                ForEach(entries) { e in
                    HStack(spacing: 12) {
                        Image(systemName: e.isDirectory ? "folder.fill" : "doc")
                            .font(.title2)
                            .foregroundColor(e.isDirectory ? .blue : .gray)
                            .frame(width: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(e.name).lineLimit(2)
                            Text("Xoá lúc \(e.deletedAt.formatted(date: .numeric, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                            Text("Vị trí cũ: Tệp của tôi/\(e.originalPath)")
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .swipeActions(edge: .leading) {
                        Button { store.restore([e]); reload() } label: {
                            Label("Khôi phục", systemImage: "arrow.uturn.backward")
                        }
                        .tint(.green)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { store.deleteForever([e]); reload() } label: {
                            Label("Xoá hẳn", systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        Button { store.restore([e]); reload() } label: {
                            Label("Khôi phục", systemImage: "arrow.uturn.backward")
                        }
                        Button(role: .destructive) { store.deleteForever([e]); reload() } label: {
                            Label("Xoá vĩnh viễn", systemImage: "trash")
                        }
                    }
                }
                if !entries.isEmpty {
                    Text("Vuốt sang phải để khôi phục, sang trái để xoá hẳn. Mục trong Thùng rác tự xoá sau 30 ngày.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .navigationTitle("Thùng rác")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { store.restore(entries); reload() } label: {
                            Label("Khôi phục tất cả", systemImage: "arrow.uturn.backward")
                        }
                        Button(role: .destructive) { confirmEmpty = true } label: {
                            Label("Dọn sạch Thùng rác", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .disabled(entries.isEmpty)
                }
            }
            .confirmationDialog("Xoá vĩnh viễn \(entries.count) mục? Không thể khôi phục.",
                                isPresented: $confirmEmpty, titleVisibility: .visible) {
                Button("Xoá vĩnh viễn", role: .destructive) {
                    store.deleteForever(entries)
                    reload()
                }
                Button("Huỷ", role: .cancel) {}
            }
            .onAppear(perform: reload)
        }
    }

    private func reload() { entries = store.trashEntries() }
}

// MARK: - Sửa file văn bản

struct TextFileEditor: View {
    @EnvironmentObject var store: FileStore
    @Environment(\.dismiss) private var dismiss
    let url: URL

    @State private var text = ""
    @State private var original = ""
    @State private var encoding: String.Encoding = .utf8
    @State private var loaded = false
    @State private var loadError: String?
    @State private var confirmDiscard = false
    @AppStorage("editorMono") private var mono = false

    private var changed: Bool { text != original }

    var body: some View {
        NavigationStack {
            Group {
                if let loadError {
                    Text(loadError).foregroundStyle(.secondary).padding()
                } else {
                    TextEditor(text: $text)
                        .font(mono ? .system(.body, design: .monospaced) : .body)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 8)
                }
            }
            .navigationTitle(url.lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") {
                        if changed { confirmDiscard = true } else { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Lưu") { save() }
                        .disabled(!changed || loadError != nil)
                }
                ToolbarItem(placement: .bottomBar) {
                    HStack {
                        Toggle(isOn: $mono) { Label("Phông code", systemImage: "chevron.left.forwardslash.chevron.right") }
                            .toggleStyle(.button)
                        Spacer()
                        Text("\(text.count) ký tự").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .confirmationDialog("Bạn có thay đổi chưa lưu.", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Lưu rồi đóng") { save(); dismiss() }
                Button("Bỏ thay đổi", role: .destructive) { dismiss() }
                Button("Tiếp tục sửa", role: .cancel) {}
            }
            .interactiveDismissDisabled(changed)
            .onAppear(perform: load)
        }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 5_000_000 {
            loadError = "File quá lớn để sửa (trên 5 MB)."
            return
        }
        var enc = String.Encoding.utf8
        if let s = try? String(contentsOf: url, usedEncoding: &enc) {
            text = s; original = s; encoding = enc
        } else if let d = try? Data(contentsOf: url) {
            if d.isEmpty {
                text = ""; original = ""; encoding = .utf8
            } else if let s = String(data: d, encoding: .utf8) ?? String(data: d, encoding: .windowsCP1252) {
                text = s; original = s; encoding = .utf8
            } else {
                loadError = "Không đọc được file này dưới dạng văn bản."
            }
        } else {
            loadError = "Không đọc được file này dưới dạng văn bản."
        }
    }

    private func save() {
        do {
            try text.write(to: url, atomically: true, encoding: encoding)
            original = text
            store.show("Đã lưu \(url.lastPathComponent)")
            store.refresh()
        } catch let err {
            store.show("Không lưu được: \(err.localizedDescription)")
        }
    }
}

// MARK: - Thông tin file

struct FileInfoView: View {
    @EnvironmentObject var store: FileStore
    @Environment(\.dismiss) private var dismiss
    let item: FileItem

    @State private var totalSize: Int64?
    @State private var fileCount = 0
    @State private var folderCount = 0
    @State private var pixelSize: CGSize?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        FileIcon(item: item, size: 56)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).font(.headline).lineLimit(3)
                            Text(kind).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    infoRow("Dung lượng", sizeText)
                    if item.isDirectory {
                        infoRow("Bên trong", totalSize == nil ? "Đang tính…" : "\(fileCount) file, \(folderCount) thư mục")
                    }
                    if let s = pixelSize {
                        infoRow("Kích thước ảnh", "\(Int(s.width)) × \(Int(s.height)) px")
                    }
                    infoRow("Ngày tạo", created)
                    infoRow("Ngày sửa", item.modified.formatted(date: .abbreviated, time: .shortened))
                    infoRow("Vị trí", location)
                }
            }
            .navigationTitle("Thông tin")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Xong") { dismiss() } }
            }
            .task { await compute() }
        }
    }

    private func infoRow(_ key: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(key).foregroundStyle(.secondary)
            Spacer(minLength: 16)
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
    }

    private var kind: String {
        if item.isDirectory { return "Thư mục" }
        if let t = UTType(filenameExtension: item.ext), let d = t.localizedDescription { return d }
        return item.ext.isEmpty ? "Tệp" : "Tệp .\(item.ext)"
    }

    private var sizeText: String {
        if item.isDirectory {
            guard let s = totalSize else { return "Đang tính…" }
            return FileStore.formatSize(s)
        }
        return "\(FileStore.formatSize(item.size)) (\(item.size.formatted()) byte)"
    }

    private var created: String {
        let d = (try? item.url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        return d?.formatted(date: .abbreviated, time: .shortened) ?? "—"
    }

    private var location: String {
        let rootPath = store.root.standardizedFileURL.path
        var parent = item.url.deletingLastPathComponent().standardizedFileURL.path
        if parent.hasPrefix(rootPath) { parent = String(parent.dropFirst(rootPath.count)) }
        return "Tệp của tôi" + parent
    }

    private func compute() async {
        let url = item.url
        if item.isDirectory {
            let r = await Task.detached(priority: .utility) { FileInfoView.folderStats(url) }.value
            await MainActor.run {
                totalSize = r.0; fileCount = r.1; folderCount = r.2
            }
        } else if FileItem.imageExts.contains(item.ext) {
            let s = await Task.detached(priority: .utility) { FileInfoView.imagePixelSize(url) }.value
            await MainActor.run { pixelSize = s }
        }
    }

    nonisolated static func folderStats(_ url: URL) -> (Int64, Int, Int) {
        let fm = FileManager.default
        guard let e = fm.enumerator(atPath: url.path) else { return (0, 0, 0) }
        var size: Int64 = 0, files = 0, folders = 0
        while let rel = e.nextObject() as? String {
            let full = url.appendingPathComponent(rel)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                folders += 1
            } else {
                files += 1
                let attrs = try? fm.attributesOfItem(atPath: full.path)
                size += (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            }
        }
        return (size, files, folders)
    }

    nonisolated static func imagePixelSize(_ url: URL) -> CGSize? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return CGSize(width: w, height: h)
    }
}

struct IdentifiedURL: Identifiable {
    let url: URL
    var id: URL { url }
}

// MARK: - Ô trong chế độ lưới

struct GridTile: View {
    let item: FileItem
    let selected: Bool
    let editing: Bool

    var body: some View {
        VStack(spacing: 6) {
            FileIcon(item: item, size: 72)
                .overlay(alignment: .bottomTrailing) {
                    if editing {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            .background(Circle().fill(.background))
                            .offset(x: 6, y: 6)
                    }
                }
            Text(item.name)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .truncationMode(.middle)
            Text(item.isDirectory ? "\(item.childCount) mục" : FileStore.formatSize(item.size))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Color.accentColor.opacity(0.15) : Color.clear))
        .contentShape(Rectangle())
    }
}
