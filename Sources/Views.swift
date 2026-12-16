import SwiftUI
import QuickLook
import QuickLookThumbnailing
import PhotosUI
import UniformTypeIdentifiers

@main
struct TepTinApp: App {
    @StateObject private var store = FileStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .onOpenURL { url in store.importExternal(url) }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var store: FileStore
    @State private var password = ""
    @State private var tab = 0
    @AppStorage("appearance") private var appearance = 0
    @StateObject private var lock = AppLock()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $tab) {
            FilesTab()
                .tabItem { Label("Tệp", systemImage: "folder.fill") }
                .tag(0)
            TransferView()
                .tabItem { Label("Truyền tệp", systemImage: "arrow.up.arrow.down.circle.fill") }
                .tag(1)
            SettingsView()
                .tabItem { Label("Cài đặt", systemImage: "gearshape.fill") }
                .tag(2)
        }
        .preferredColorScheme(appearance == 1 ? .light : (appearance == 2 ? .dark : nil))
        .onAppear {
            store.purgeOldTrash()
            lock.lockIfNeeded()
            lock.unlock()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { lock.lockIfNeeded() }
            if phase == .active { lock.unlock() }
        }
        .onOpenURL { _ in tab = 0 }
        .overlay {
            if let msg = store.busy {
                BusyOverlay(message: msg, progress: store.progress,
                            canCancel: store.canCancel, onCancel: { store.cancelTask() })
            }
        }
        .overlay(alignment: .bottom) {
            if let t = store.toast {
                Text(t)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.horizontal, 20)
                    .padding(.bottom, 130)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onTapGesture { store.toast = nil }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: store.toast)
        .alert("Nhập mật khẩu",
               isPresented: Binding(get: { store.passwordRequest != nil }, set: { _ in })) {
            SecureField("Mật khẩu", text: $password)
            Button("Giải nén") {
                if let url = store.passwordRequest {
                    store.passwordRequest = nil
                    store.extract(url, password: password)
                }
                password = ""
            }
            Button("Huỷ", role: .cancel) {
                store.passwordRequest = nil
                password = ""
            }
        } message: {
            Text(store.passwordWasWrong ? "Sai mật khẩu, hãy thử lại." : "File \(store.passwordRequest?.lastPathComponent ?? "") được đặt mật khẩu.")
        }
        .overlay {
            if lock.locked {
                LockScreen { lock.unlock() }
                    .transition(.opacity)
            }
        }
    }
}

struct FilesTab: View {
    @EnvironmentObject var store: FileStore
    @State private var path: [URL] = []

    var body: some View {
        NavigationStack(path: $path) {
            FolderView(dir: store.root, title: "Tệp", isRoot: true, path: $path)
                .navigationDestination(for: URL.self) { url in
                    FolderView(dir: url, title: url.lastPathComponent, isRoot: false, path: $path)
                }
        }
    }
}

struct BusyOverlay: View {
    let message: String
    let progress: Double?
    var canCancel = false
    var onCancel: () -> Void = {}

    var body: some View {
        ZStack {
            Color.black.opacity(0.25).ignoresSafeArea()
            VStack(spacing: 14) {
                if let p = progress {
                    ProgressView(value: p)
                        .frame(width: 200)
                    Text("\(Int(p * 100))%").font(.headline.monospacedDigit())
                } else {
                    ProgressView().controlSize(.large)
                }
                Text(message)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                if canCancel {
                    Button("Huỷ", role: .cancel, action: onCancel)
                        .buttonStyle(.bordered)
                }
            }
            .padding(24)
            .frame(maxWidth: 280)
            .roundedBar(radius: 26)
        }
    }
}

// MARK: - Thư mục

struct FolderView: View {
    @EnvironmentObject var store: FileStore
    let dir: URL
    let title: String
    let isRoot: Bool
    @Binding var path: [URL]

    @State private var items: [FileItem] = []
    @State private var search = ""
    @AppStorage("sortMode") private var sortRaw = SortMode.name.rawValue
    @State private var selection = Set<URL>()
    @State private var editMode: EditMode = .inactive
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var renaming: FileItem?
    @State private var renameText = ""
    @State private var showImporter = false
    @State private var showPhotos = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var preview: URL?
    @State private var archiveItem: FileItem?
    @State private var pendingDelete: [URL] = []
    @State private var showDeleteConfirm = false
    @State private var showTrash = false
    @State private var showNewText = false
    @State private var newTextName = ""
    @State private var editingURL: IdentifiedURL?
    @State private var infoItem: FileItem?
    @AppStorage("gridView") private var grid = false
    @AppStorage("deepSearch") private var deep = false
    @State private var deepResults: [FileItem] = []
    @State private var deepLocations: [URL: String] = [:]
    @State private var searching = false
    @State private var actionItem: FileItem?
    @State private var extItem: FileItem?
    @State private var extText = ""
    @State private var pickerTarget: FolderPickTarget?
    @State private var shareTarget: ShareTarget?
    @State private var loaded = false
    @State private var freeText: String?
    @State private var zipTargets: [URL] = []
    @State private var zipPassword = ""
    @State private var showZipPassword = false

    private var sort: SortMode { SortMode(rawValue: sortRaw) ?? .name }

    private var shown: [FileItem] {
        let base: [FileItem]
        if search.isEmpty {
            base = items
        } else if deep {
            base = deepResults
        } else {
            base = items.filter { $0.name.localizedCaseInsensitiveContains(search) }
        }
        return base.sorted { sort.less($0, $1) }
    }

    private var previewables: [URL] { shown.filter { !$0.isDirectory }.map(\.url) }
    private var isEditing: Bool { editMode.isEditing }

    var body: some View {
        content
        .environment(\.editMode, $editMode)
        .overlay {
            if loaded && shown.isEmpty { emptyState }
        }
        .navigationTitle(isEditing ? "Đã chọn \(selection.count)" : title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Tìm trong thư mục này")
        .task(id: "\(search)|\(deep)|\(store.version)") { await runDeepSearch() }
        .refreshable { reload() }
        .toolbar { toolbarContent }
        .safeAreaInset(edge: .bottom) { bottomBar }
        .onAppear(perform: reload)
        .onChange(of: store.version) { _ in reload() }
        .quickLookPreview($preview, in: previewables)
        .sheet(isPresented: $showImporter) {
            DocumentPicker { urls in
                store.importFiles(urls, into: dir, move: true)
            }
            .ignoresSafeArea()
        }
        .photosPicker(isPresented: $showPhotos,
                      selection: $photoItems,
                      maxSelectionCount: nil,
                      matching: .any(of: [.images, .videos]))
        .onChange(of: photoItems) { picked in
            guard !picked.isEmpty else { return }
            store.importPhotos(picked, into: dir)
            photoItems = []
        }
        .sheet(item: $archiveItem) { item in
            ArchiveSheet(item: item).environmentObject(store)
        }
        .sheet(isPresented: $showTrash) {
            TrashView().environmentObject(store)
        }
        .sheet(item: $editingURL) { target in
            TextFileEditor(url: target.url).environmentObject(store)
        }
        .sheet(item: $infoItem) { item in
            FileInfoView(item: item).environmentObject(store)
        }
        .sheet(item: $pickerTarget) { target in
            FolderPicker(sources: target.urls, copy: target.copy).environmentObject(store)
        }
        .sheet(item: $shareTarget) { target in
            ActivityView(items: target.urls)
                .presentationDetents([.medium, .large])
                .ignoresSafeArea()
        }
        .confirmationDialog(actionItem?.name ?? "",
                            isPresented: Binding(get: { actionItem != nil }, set: { if !$0 { actionItem = nil } }),
                            titleVisibility: .visible,
                            presenting: actionItem) { item in
            actionButtons(for: item)
        }
        .alert("Đổi đuôi file",
               isPresented: Binding(get: { extItem != nil }, set: { if !$0 { extItem = nil } })) {
            TextField("Đuôi mới (vd. zip, mp4, txt)", text: $extText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Lưu") {
                if let item = extItem {
                    let base = item.url.deletingPathExtension().lastPathComponent
                    let e = extText.trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespaces))
                    store.rename(item, to: e.isEmpty ? base : base + "." + e)
                }
                extItem = nil
            }
            Button("Huỷ", role: .cancel) { extItem = nil }
        } message: {
            Text("Đổi đuôi có thể làm file không mở được nếu đuôi mới không đúng loại file.")
        }
        .alert("Nén ZIP có mật khẩu", isPresented: $showZipPassword) {
            SecureField("Mật khẩu", text: $zipPassword)
            Button("Nén") {
                if !zipPassword.isEmpty { store.compress(zipTargets, in: dir, password: zipPassword) }
                zipPassword = ""
                zipTargets = []
            }
            Button("Huỷ", role: .cancel) { zipPassword = ""; zipTargets = [] }
        } message: {
            Text("Nhớ kỹ mật khẩu: quên mật khẩu thì không mở lại được file ZIP.")
        }
        .alert("Thư mục mới", isPresented: $showNewFolder) {
            TextField("Tên thư mục", text: $newFolderName)
            Button("Tạo") { store.createFolder(named: newFolderName, in: dir) }
            Button("Huỷ", role: .cancel) {}
        }
        .alert("Tệp văn bản mới", isPresented: $showNewText) {
            TextField("Tên file (vd. ghi-chu.txt)", text: $newTextName)
            Button("Tạo") {
                if let url = store.createTextFile(named: newTextName, in: dir) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        editingURL = IdentifiedURL(url: url)
                    }
                }
            }
            Button("Huỷ", role: .cancel) {}
        }
        .alert("Đổi tên",
               isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Tên mới", text: $renameText)
            Button("Lưu") {
                if let item = renaming { store.rename(item, to: renameText) }
                renaming = nil
            }
            Button("Huỷ", role: .cancel) { renaming = nil }
        }
        .confirmationDialog("Chuyển \(pendingDelete.count) mục vào Thùng rác?",
                            isPresented: $showDeleteConfirm,
                            titleVisibility: .visible) {
            Button("Chuyển vào Thùng rác", role: .destructive) {
                store.moveToTrash(pendingDelete)
                pendingDelete = []
                endEditing()
            }
            Button("Huỷ", role: .cancel) { pendingDelete = [] }
        } message: {
            Text("Bạn có thể khôi phục trong Thùng rác (menu ＋) trong vòng 30 ngày.")
        }
    }

    @ViewBuilder
    private var content: some View {
        if grid { gridView } else { listView }
    }

    private var deepToggle: some View {
        Toggle(isOn: $deep) {
            Label(searching ? "Đang tìm trong thư mục con…" : "Tìm cả trong thư mục con", systemImage: "magnifyingglass")
                .font(.subheadline)
        }
    }

    private var gridView: some View {
        ScrollView {
            if !search.isEmpty {
                deepToggle.padding(.horizontal).padding(.top, 8)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 12)], spacing: 16) {
                ForEach(shown) { item in
                    Button { tap(item) } label: {
                        GridTile(item: item, selected: isEditing && selection.contains(item.url), editing: isEditing)
                    }
                    .buttonStyle(.plain)
                    .contextMenu { menu(for: item) }
                }
            }
            .padding(12)
            if isRoot, !shown.isEmpty, let free = freeText {
                Text("Còn trống \(free) trên máy")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 12)
            }
        }
    }

    private var listView: some View {
        List(selection: isEditing ? $selection : nil) {
            if !search.isEmpty {
                deepToggle
            }
            ForEach(shown) { item in
                row(item).tag(item.url)
            }
            if isRoot, !shown.isEmpty, let free = freeText {
                Text("Còn trống \(free) trên máy")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.insetGrouped)
    }

    // MARK: Hàng

    @ViewBuilder
    private func row(_ item: FileItem) -> some View {
        HStack(spacing: 4) {
            if isEditing {
                FileRow(item: item, location: deep && !search.isEmpty ? deepLocations[item.url] : nil)
            } else {
                Button { tap(item) } label: {
                    FileRow(item: item, location: deep && !search.isEmpty ? deepLocations[item.url] : nil)
                }
                .buttonStyle(.plain)
            }
            if !isEditing {
                Button { actionItem = item } label: {
                    Image(systemName: "ellipsis")
                        .rotationEffect(.degrees(90))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
        .contextMenu { menu(for: item) }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { askDelete([item.url]) } label: { Label("Xoá", systemImage: "trash") }
            Button { startRename(item) } label: { Label("Đổi tên", systemImage: "pencil") }
                .tint(.blue)
        }
        .swipeActions(edge: .leading) {
            if item.isArchive {
                Button { store.extract(item.url) } label: { Label("Giải nén", systemImage: "archivebox") }
                    .tint(.orange)
            } else {
                Button { store.compress([item.url], in: dir) } label: { Label("Nén", systemImage: "doc.zipper") }
                    .tint(.indigo)
            }
        }
    }

    /// Bảng thao tác khi bấm nút ⋮
    @ViewBuilder
    private func actionButtons(for item: FileItem) -> some View {
        if item.isArchive {
            Button("Giải nén") { later { store.extract(item.url) } }
            Button("Xem bên trong") { later { archiveItem = item } }
        } else if !item.isDirectory {
            Button("Mở") { later { open(item) } }
        }
        Button("Đổi tên") { later { startRename(item) } }
        if !item.isDirectory {
            Button("Đổi đuôi file") { later { extText = item.ext; extItem = item } }
        }
        Button("Di chuyển đến…") { later { pickerTarget = FolderPickTarget(urls: [item.url], copy: false) } }
        Button("Sao chép đến…") { later { pickerTarget = FolderPickTarget(urls: [item.url], copy: true) } }
        Button("Gửi / Mở bằng app khác…") { later { shareTarget = ShareTarget(urls: [item.url]) } }
        Button("Nén thành ZIP") { later { store.compress([item.url], in: dir) } }
        Button("Nén ZIP có mật khẩu") { later { askZipPassword([item.url]) } }
        if !item.isDirectory && item.ext != "pdf" && PDFExporter.canExport(item.url) {
            Button("Xuất PDF") { later { store.exportPDF([item.url], in: dir) } }
        }
        if !item.isDirectory && FileStore.isEditableText(item.url) {
            Button("Sửa văn bản") { later { editingURL = IdentifiedURL(url: item.url) } }
        }
        Button("Thông tin") { later { infoItem = item } }
        Button("Xoá", role: .destructive) { later { askDelete([item.url]) } }
        Button("Huỷ", role: .cancel) {}
    }

    @ViewBuilder
    private func menu(for item: FileItem) -> some View {
        if !item.isDirectory {
            Button { open(item) } label: { Label(item.isArchive ? "Xem bên trong" : "Mở", systemImage: "eye") }
        }
        if item.isArchive {
            Button { store.extract(item.url) } label: { Label("Giải nén", systemImage: "archivebox") }
        }
        Button { store.compress([item.url], in: dir) } label: { Label("Nén thành ZIP", systemImage: "doc.zipper") }
        if !item.isDirectory && item.ext != "pdf" && PDFExporter.canExport(item.url) {
            Button { store.exportPDF([item.url], in: dir) } label: { Label("Xuất PDF", systemImage: "doc.richtext") }
        }
        if !item.isDirectory && FileStore.isEditableText(item.url) {
            Button { editingURL = IdentifiedURL(url: item.url) } label: { Label("Sửa văn bản", systemImage: "square.and.pencil") }
        }
        Button { infoItem = item } label: { Label("Thông tin", systemImage: "info.circle") }
        Divider()
        Button { startRename(item) } label: { Label("Đổi tên", systemImage: "pencil") }
        Button { store.setClipboard([item.url], cut: false) } label: { Label("Sao chép", systemImage: "doc.on.doc") }
        Button { store.setClipboard([item.url], cut: true) } label: { Label("Cắt", systemImage: "scissors") }
        Button { store.duplicate(item.url) } label: { Label("Nhân bản", systemImage: "plus.square.on.square") }
        ShareLink(item: item.url) { Label("Chia sẻ / Lưu vào Tệp", systemImage: "square.and.arrow.up") }
        Divider()
        Button(role: .destructive) { askDelete([item.url]) } label: { Label("Xoá", systemImage: "trash") }
    }

    // MARK: Thanh công cụ

    private var allSelected: Bool { !shown.isEmpty && selection.count >= shown.count }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            if isEditing {
                Button(allSelected ? "Bỏ chọn" : "Chọn tất cả") {
                    if allSelected { selection.removeAll() } else { selection = Set(shown.map(\.url)) }
                }
            } else {
                Menu {
                    Picker(selection: $sortRaw) {
                        ForEach(SortMode.allCases) { m in
                            Text(m.title).tag(m.rawValue)
                        }
                    } label: {
                        Label("Sắp xếp theo", systemImage: "arrow.up.arrow.down")
                    }
                    Button { withAnimation { grid.toggle() } } label: {
                        Label(grid ? "Xem dạng danh sách" : "Xem dạng lưới", systemImage: grid ? "list.bullet" : "square.grid.2x2")
                    }
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                }
            }
        }
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            if !isEditing {
                Menu {
                    Button { newFolderName = ""; showNewFolder = true } label: {
                        Label("Thư mục mới", systemImage: "folder.badge.plus")
                    }
                    Button { newTextName = ""; showNewText = true } label: {
                        Label("Tệp văn bản mới", systemImage: "doc.badge.plus")
                    }
                    Divider()
                    Button { showImporter = true } label: {
                        Label("Nhập từ app Tệp", systemImage: "folder")
                    }
                    Button { showPhotos = true } label: {
                        Label("Nhập từ Ảnh", systemImage: "photo.on.rectangle")
                    }
                    if !store.clipboard.isEmpty {
                        Divider()
                        Button { store.paste(into: dir) } label: {
                            Label("Dán \(store.clipboard.count) mục", systemImage: "doc.on.clipboard")
                        }
                    }
                    Divider()
                    Button { showTrash = true } label: {
                        Label("Thùng rác", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "plus")
                }
            }
            Button(isEditing ? "Xong" : "Sửa") {
                withAnimation {
                    editMode = isEditing ? .inactive : .active
                    selection.removeAll()
                }
            }
            .fontWeight(isEditing ? .semibold : .regular)
            .disabled(!isEditing && items.isEmpty)
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        if isEditing {
            let urls = Array(selection)
            HStack(spacing: 0) {
                ShareLink(items: urls) {
                    barLabel("Chia sẻ", "square.and.arrow.up")
                }
                .disabled(urls.isEmpty)
                barButton("Di chuyển", "folder") { pickerTarget = FolderPickTarget(urls: urls, copy: false); endEditing() }
                barButton("Sao chép", "doc.on.doc") { pickerTarget = FolderPickTarget(urls: urls, copy: true); endEditing() }
                Menu {
                    Button { store.compress(urls, in: dir); endEditing() } label: {
                        Label("Nén ZIP", systemImage: "doc.zipper")
                    }
                    Button { askZipPassword(urls); endEditing() } label: {
                        Label("Nén ZIP có mật khẩu", systemImage: "lock.doc")
                    }
                } label: {
                    barLabel("Nén", "doc.zipper")
                }
                .disabled(urls.isEmpty)
                barButton("PDF", "doc.richtext") { store.exportPDF(urls, in: dir); endEditing() }
                barButton("Xoá", "trash", role: .destructive) { askDelete(urls) }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 6)
            .roundedBar()
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
        } else if !store.clipboard.isEmpty {
            HStack {
                Image(systemName: store.clipboardIsCut ? "scissors" : "doc.on.doc")
                Text("\(store.clipboard.count) mục đang chờ dán")
                    .font(.subheadline)
                Spacer()
                Button("Huỷ") { store.clipboard = [] }
                Button {
                    store.paste(into: dir)
                } label: {
                    Text("Dán vào đây").bold()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            .roundedBar()
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
        }
    }

    private func barLabel(_ title: String, _ icon: String) -> some View {
        VStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 19))
            Text(title).font(.caption2)
        }
        .frame(maxWidth: .infinity)
    }

    private func barButton(_ title: String, _ icon: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            barLabel(title, icon)
        }
        .disabled(selection.isEmpty)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: search.isEmpty ? "folder" : "magnifyingglass")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text(search.isEmpty ? "Thư mục trống" : (searching ? "Đang tìm…" : "Không tìm thấy"))
                .font(.headline)
            if search.isEmpty {
                Text("Bấm ＋ ở góc trên để thêm file từ app Tệp hoặc Ảnh.\nHoặc ở app khác chọn Chia sẻ → Quản Lý Tệp.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding()
    }

    // MARK: Hành động

    private func runDeepSearch() async {
        guard deep, !search.isEmpty else {
            deepResults = []
            deepLocations = [:]
            searching = false
            return
        }
        searching = true
        try? await Task.sleep(nanoseconds: 300_000_000)
        if Task.isCancelled { return }
        let q = search
        let d = dir
        let found = await Task.detached(priority: .userInitiated) {
            FileStore.deepSearch(in: d, query: q)
        }.value
        if Task.isCancelled { return }
        deepResults = found.map { $0.0 }
        var locs: [URL: String] = [:]
        for (item, loc) in found { locs[item.url] = loc }
        deepLocations = locs
        searching = false
    }

    /// Đọc thư mục ở luồng nền để giao diện không bị khựng với thư mục nhiều file
    private func reload() {
        let d = dir
        let s = store
        let root = isRoot
        Task {
            let list = await Task.detached(priority: .userInitiated) { s.items(in: d) }.value
            items = list
            let urls = Set(list.map(\.url))
            selection = selection.filter { urls.contains($0) }
            if root { freeText = s.freeSpace() }
            loaded = true
        }
    }

    private func askZipPassword(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        zipTargets = urls
        zipPassword = ""
        showZipPassword = true
    }

    private func tap(_ item: FileItem) {
        if isEditing {
            // Danh sách tự xử lý việc tích chọn; ở chế độ lưới thì tự làm
            if grid {
                if selection.contains(item.url) { selection.remove(item.url) } else { selection.insert(item.url) }
            }
            return
        } else if item.isDirectory {
            path.append(item.url)
        } else {
            open(item)
        }
    }

    private func open(_ item: FileItem) {
        if item.isDirectory {
            path.append(item.url)
        } else if item.isArchive {
            archiveItem = item
        } else {
            preview = item.url
        }
    }

    /// Đợi bảng thao tác đóng hẳn rồi mới mở màn hình khác
    private func later(_ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: action)
    }

    private func startRename(_ item: FileItem) {
        renameText = item.name
        renaming = item
    }

    private func askDelete(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingDelete = urls
        showDeleteConfirm = true
    }

    private func endEditing() {
        withAnimation {
            editMode = .inactive
            selection.removeAll()
        }
    }
}

// MARK: - Hàng file

struct FileRow: View {
    let item: FileItem
    var location: String? = nil

    static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "vi_VN")
        f.unitsStyle = .full
        return f
    }()

    var body: some View {
        HStack(spacing: 12) {
            FileIcon(item: item)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .lineLimit(2)
                    .truncationMode(.middle)
                HStack(spacing: 10) {
                    Text(item.isDirectory ? "\(item.childCount) mục" : FileStore.formatSize(item.size))
                    Text(FileRow.relative.localizedString(for: item.modified, relativeTo: Date()))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let location {
                    Text(location)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            Spacer(minLength: 0)
            if item.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

struct FileIcon: View {
    let item: FileItem
    var size: CGFloat = 40
    @State private var thumb: UIImage?

    /// Bộ nhớ đệm ảnh thu nhỏ, tránh tạo lại mỗi lần cuộn
    static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 600
        return c
    }()

    private var cacheKey: NSString {
        "\(item.url.path)|\(item.size)|\(item.modified.timeIntervalSince1970)|\(Int(size))" as NSString
    }

    var body: some View {
        Group {
            if let t = thumb ?? (item.wantsThumbnail ? FileIcon.cache.object(forKey: cacheKey) : nil) {
                Image(uiImage: t)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.15))
            } else {
                Image(systemName: item.icon)
                    .font(.system(size: size * 0.65))
                    .foregroundStyle(item.tint)
                    .frame(width: size, height: size)
            }
        }
        .task(id: item.url) {
            guard item.wantsThumbnail, FileIcon.cache.object(forKey: cacheKey) == nil else { return }
            let request = QLThumbnailGenerator.Request(fileAt: item.url,
                                                       size: CGSize(width: size * 2, height: size * 2),
                                                       scale: 2,
                                                       representationTypes: .thumbnail)
            if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) {
                let img = rep.uiImage
                let key = cacheKey
                FileIcon.cache.setObject(img, forKey: key)
                await MainActor.run { thumb = img }
            }
        }
    }
}

// MARK: - Xem file nén

struct ArchiveSheet: View {
    @EnvironmentObject var store: FileStore
    @Environment(\.dismiss) private var dismiss
    let item: FileItem

    @State private var entries: [ArchiveEntry] = []
    @State private var loading = true
    @State private var errorText: String?
    @State private var truncated = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        FileIcon(item: item)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name).font(.headline).lineLimit(2)
                            Text(FileStore.formatSize(item.size)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Button {
                        dismiss()
                        store.extract(item.url)
                    } label: {
                        Label("Giải nén vào thư mục mới", systemImage: "archivebox.fill")
                            .font(.body.bold())
                    }
                    ShareLink(item: item.url) {
                        Label("Chia sẻ / Mở bằng app khác", systemImage: "square.and.arrow.up")
                    }
                }

                Section {
                    if loading {
                        HStack { ProgressView(); Text("Đang đọc danh sách…").foregroundStyle(.secondary) }
                    } else if let errorText {
                        Text(errorText).foregroundStyle(.secondary)
                    } else {
                        ForEach(entries) { e in
                            HStack(spacing: 10) {
                                Image(systemName: e.isDirectory ? "folder.fill" : "doc")
                                    .foregroundColor(e.isDirectory ? .blue : .secondary)
                                    .frame(width: 22)
                                Text(e.path)
                                    .font(.footnote)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                if !e.isDirectory {
                                    Text(FileStore.formatSize(e.size))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        if truncated {
                            Text("Chỉ hiện \(entries.count) mục đầu tiên.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text(loading ? "Bên trong" : "Bên trong · \(entries.count) mục")
                }
            }
            .navigationTitle("File nén")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
            .task { await load() }
        }
    }

    private func load() async {
        let url = item.url
        let result = await Task.detached(priority: .userInitiated) {
            Result { try ArchiveService.list(url) }
        }.value
        await MainActor.run {
            loading = false
            switch result {
            case .success(let r):
                entries = r.entries
                truncated = r.truncated
            case .failure(let e):
                if (e as? ArchiveError) == .needsPassword {
                    errorText = "File có mật khẩu. Bấm \"Giải nén\" để nhập mật khẩu."
                } else {
                    errorText = e.localizedDescription
                }
            }
        }
    }
}

// MARK: - Chọn file từ app Tệp

struct DocumentPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // asCopy: iOS tự tải file (kể cả từ iCloud) rồi đưa bản sao cho app
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item, .data, .content, .archive],
                                                    asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }
    }
}

// MARK: - Bo tròn kiểu iOS 26/27

extension View {
    /// Nền kính bo tròn (Liquid Glass trên iOS 26 trở lên, vật liệu mờ trên bản cũ)
    @ViewBuilder
    func roundedBar(radius: CGFloat = 28) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        } else {
            self.background(.regularMaterial, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
    }
}
