import SwiftUI
import Network
import UIKit

// MARK: - Kiểu dữ liệu nhỏ

struct FolderPickTarget: Identifiable {
    let id = UUID()
    let urls: [URL]
    let copy: Bool
}

struct ShareTarget: Identifiable {
    let id = UUID()
    let urls: [URL]
}

/// Bảng chia sẻ của iOS (Gửi / Mở bằng app khác)
struct ActivityView: UIViewControllerRepresentable {
    let items: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

extension FileStore {
    /// Di chuyển hoặc sao chép tới thư mục đích
    func transfer(_ sources: [URL], to dir: URL, copy: Bool) {
        clipboard = sources
        clipboardIsCut = !copy
        paste(into: dir)
        clipboard = []
    }
}

// MARK: - Chọn thư mục đích

struct FolderPicker: View {
    @EnvironmentObject var store: FileStore
    @Environment(\.dismiss) private var dismiss
    let sources: [URL]
    let copy: Bool

    var body: some View {
        NavigationStack {
            FolderPickerLevel(dir: store.root, title: "Tệp", sources: sources, copy: copy) {
                dismiss()
            }
        }
    }
}

struct FolderPickerLevel: View {
    @EnvironmentObject var store: FileStore
    let dir: URL
    let title: String
    let sources: [URL]
    let copy: Bool
    let close: () -> Void

    @State private var folders: [URL] = []
    @State private var showNew = false
    @State private var newName = ""

    private var sameFolder: Bool {
        sources.allSatisfy { $0.deletingLastPathComponent().standardizedFileURL.path == dir.standardizedFileURL.path }
    }

    var body: some View {
        List {
            ForEach(folders, id: \.self) { f in
                NavigationLink {
                    FolderPickerLevel(dir: f, title: f.lastPathComponent, sources: sources, copy: copy, close: close)
                } label: {
                    Label(f.lastPathComponent, systemImage: "folder.fill")
                }
            }
        }
        .overlay {
            if folders.isEmpty {
                Text("Không có thư mục con").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Huỷ") { close() }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { newName = ""; showNew = true } label: {
                    Image(systemName: "folder.badge.plus")
                }
            }
            ToolbarItem(placement: .bottomBar) {
                Button {
                    store.transfer(sources, to: dir, copy: copy)
                    close()
                } label: {
                    Text(copy ? "Sao chép vào đây" : "Chuyển vào đây")
                        .bold()
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!copy && sameFolder)
            }
        }
        .alert("Thư mục mới", isPresented: $showNew) {
            TextField("Tên thư mục", text: $newName)
            Button("Tạo") {
                store.createFolder(named: newName, in: dir)
                reload()
            }
            Button("Huỷ", role: .cancel) {}
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        let src = Set(sources.map { $0.standardizedFileURL.path })
        folders = store.items(in: dir)
            .filter { $0.isDirectory && !src.contains($0.url.standardizedFileURL.path) }
            .map(\.url)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

// MARK: - Truyền tệp qua Wi‑Fi

final class WiFiServer: ObservableObject {
    static let shared = WiFiServer()

    @Published var running = false
    @Published var address: String?
    @Published var lastEvent: String?
    let port: UInt16 = 8080
    var onChange: (() -> Void)?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "teptin.wifi")
    private let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    func start() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            guard let p = NWEndpoint.Port(rawValue: port) else { return }
            let l = try NWListener(using: params, on: p)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.running = true
                        self.address = WiFiServer.wifiAddress()
                    case .failed(let e):
                        self.lastEvent = "Lỗi: \(e.localizedDescription)"
                        self.stop()
                    case .cancelled:
                        self.running = false
                    default:
                        break
                    }
                }
            }
            l.start(queue: queue)
            listener = l
            UIApplication.shared.isIdleTimerDisabled = true
        } catch {
            lastEvent = "Không mở được cổng \(port): \(error.localizedDescription)"
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        running = false
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func event(_ text: String) {
        DispatchQueue.main.async {
            self.lastEvent = text
            self.onChange?()
        }
    }

    // MARK: Đọc yêu cầu HTTP

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        readHeader(c, buffer: Data())
    }

    private func readHeader(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf.subdata(in: buf.startIndex..<r.lowerBound), as: UTF8.self)
                let rest = buf.subdata(in: r.upperBound..<buf.endIndex)
                self.route(c, head: head, body: rest)
            } else if error != nil || isComplete || buf.count > 65536 {
                c.cancel()
            } else {
                self.readHeader(c, buffer: buf)
            }
        }
    }

    private func route(_ c: NWConnection, head: String, body: Data) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { c.cancel(); return }
        let method = String(parts[0])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let i = line.firstIndex(of: ":") {
                headers[line[..<i].lowercased()] = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let comps = URLComponents(string: "http://x" + String(parts[1]))
        let path = comps?.path ?? "/"
        var q: [String: String] = [:]
        for item in comps?.queryItems ?? [] { q[item.name] = item.value ?? "" }

        switch (method, path) {
        case ("GET", "/"):
            send(c, type: "text/html; charset=utf-8", body: Data(WiFiServer.page.utf8))
        case ("GET", "/api/list"):
            list(c, rel: q["path"] ?? "")
        case ("GET", "/download"):
            guard let url = resolve(q["path"] ?? ""), !isDir(url) else { notFound(c); return }
            sendFile(c, url: url)
        case ("POST", "/upload"):
            guard let dir = resolve(q["path"] ?? ""), isDir(dir) else { notFound(c); return }
            let name = safeName(q["name"] ?? "file")
            let length = Int(headers["content-length"] ?? "") ?? 0
            receiveUpload(c, dir: dir, name: name, length: length, first: body)
        case ("POST", "/mkdir"):
            guard let dir = resolve(q["path"] ?? ""), isDir(dir) else { notFound(c); return }
            let target = dir.appendingPathComponent(safeName(q["name"] ?? "Thu muc moi"))
            try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            event("Đã tạo thư mục \(target.lastPathComponent)")
            send(c, type: "application/json", body: Data("{\"ok\":true}".utf8))
        default:
            notFound(c)
        }
    }

    // MARK: Đường dẫn an toàn

    private func resolve(_ rel: String) -> URL? {
        let parts = rel.split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." }
        if parts.contains("..") { return nil }
        var url = root
        for p in parts { url.appendPathComponent(p) }
        return url
    }

    private func safeName(_ name: String) -> String {
        let n = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: "\\", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty || n == "." || n == ".." { return "file" }
        return n
    }

    private func isDir(_ url: URL) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &d) && d.boolValue
    }

    private func unique(_ url: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) { return url }
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        var i = 2
        while true {
            let name = ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)"
            let c = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: c.path) { return c }
            i += 1
        }
    }

    // MARK: Trả lời

    private func send(_ c: NWConnection, status: String = "200 OK", type: String, body: Data) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
        var d = Data(head.utf8)
        d.append(body)
        c.send(content: d, completion: .contentProcessed { _ in c.cancel() })
    }

    private func notFound(_ c: NWConnection) {
        send(c, status: "404 Not Found", type: "text/plain; charset=utf-8", body: Data("Không tìm thấy".utf8))
    }

    private func list(_ c: NWConnection, rel: String) {
        guard let dir = resolve(rel), isDir(dir) else { notFound(c); return }
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }
        var arr: [[String: Any]] = []
        for n in names {
            let u = dir.appendingPathComponent(n)
            let d = isDir(u)
            let size = ((try? fm.attributesOfItem(atPath: u.path))?[.size] as? NSNumber)?.int64Value ?? 0
            arr.append(["name": n, "dir": d, "size": d ? 0 : size])
        }
        arr.sort {
            let ad = $0["dir"] as? Bool ?? false, bd = $1["dir"] as? Bool ?? false
            if ad != bd { return ad }
            return ($0["name"] as? String ?? "").localizedStandardCompare($1["name"] as? String ?? "") == .orderedAscending
        }
        let data = (try? JSONSerialization.data(withJSONObject: arr)) ?? Data("[]".utf8)
        send(c, type: "application/json; charset=utf-8", body: data)
    }

    private func sendFile(_ c: NWConnection, url: URL) {
        guard let h = try? FileHandle(forReadingFrom: url) else { notFound(c); return }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
        let encoded = url.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file"
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(size)\r\nContent-Disposition: attachment; filename*=UTF-8''\(encoded)\r\nConnection: close\r\n\r\n"
        event("Đang gửi \(url.lastPathComponent)…")
        c.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] err in
            if err != nil { try? h.close(); c.cancel(); return }
            self?.pump(c, h, name: url.lastPathComponent)
        })
    }

    private func pump(_ c: NWConnection, _ h: FileHandle, name: String) {
        let chunk = h.readData(ofLength: 256 * 1024)
        if chunk.isEmpty {
            try? h.close()
            event("Đã gửi \(name)")
            c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
            return
        }
        c.send(content: chunk, completion: .contentProcessed { [weak self] err in
            if err != nil { try? h.close(); c.cancel(); return }
            self?.pump(c, h, name: name)
        })
    }

    private func receiveUpload(_ c: NWConnection, dir: URL, name: String, length: Int, first: Data) {
        let dest = unique(dir.appendingPathComponent(name))
        guard FileManager.default.createFile(atPath: dest.path, contents: nil),
              let h = FileHandle(forWritingAtPath: dest.path) else { notFound(c); return }
        event("Đang nhận \(dest.lastPathComponent)…")
        if !first.isEmpty { h.write(first) }
        readBody(c, handle: h, dest: dest, remaining: length - first.count)
    }

    private func readBody(_ c: NWConnection, handle: FileHandle, dest: URL, remaining: Int) {
        if remaining <= 0 {
            try? handle.close()
            event("Đã nhận \(dest.lastPathComponent)")
            send(c, type: "application/json", body: Data("{\"ok\":true}".utf8))
            return
        }
        c.receive(minimumIncompleteLength: 1, maximumLength: min(remaining, 1 << 20)) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var left = remaining
            if let data, !data.isEmpty {
                handle.write(data)
                left -= data.count
            }
            if error != nil || (isComplete && left > 0) {
                try? handle.close()
                try? FileManager.default.removeItem(at: dest)
                self.event("Nhận \(dest.lastPathComponent) bị gián đoạn")
                c.cancel()
                return
            }
            self.readBody(c, handle: handle, dest: dest, remaining: left)
        }
    }

    // MARK: Địa chỉ IP Wi‑Fi

    static func wifiAddress() -> String? {
        var result: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let iface = ptr.pointee
            guard let sa = iface.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: iface.ifa_name)
            guard name == "en0" || name.hasPrefix("bridge") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result = String(cString: host)
                if name == "en0" { break }
            }
        }
        return result
    }

    // MARK: Trang web cho máy tính

    static let page = #"""
<!doctype html>
<html lang="vi"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Quản Lý Tệp</title>
<style>
body{font-family:-apple-system,Segoe UI,Roboto,sans-serif;margin:0;background:#f2f2f7;color:#1c1c1e}
header{background:#fff;padding:16px 24px;border-bottom:1px solid #ddd;position:sticky;top:0}
h1{font-size:20px;margin:0 0 6px}
#crumbs a{color:#0a84ff;text-decoration:none}
main{max-width:900px;margin:20px auto;padding:0 16px}
#drop{border:2px dashed #b0b0b8;border-radius:12px;padding:22px;text-align:center;background:#fff;margin-bottom:14px}
#drop.on{border-color:#0a84ff;background:#eaf3ff}
.btn{display:inline-block;background:#0a84ff;color:#fff;border:0;border-radius:8px;padding:8px 14px;font-size:14px;cursor:pointer}
.btn2{background:#e5e5ea;color:#1c1c1e}
#prog{min-height:20px;font-size:14px;color:#555;margin:6px 0 10px}
table{width:100%;border-collapse:collapse;background:#fff;border-radius:12px;overflow:hidden}
td{padding:11px 14px;border-bottom:1px solid #eee;font-size:15px}
td.s{color:#888;text-align:right;white-space:nowrap;width:110px}
td a{color:#1c1c1e;text-decoration:none}
td a:hover{color:#0a84ff}
</style></head><body>
<header><h1>📁 Quản Lý Tệp</h1><div id="crumbs"></div></header>
<main>
<div id="drop">Kéo thả file vào đây, hoặc
<label class="btn">Chọn file<input type="file" id="pick" multiple hidden></label>
<button class="btn btn2" id="mk">Thư mục mới</button></div>
<div id="prog"></div>
<table><tbody id="list"></tbody></table>
</main>
<script>
let cur='';
const $=id=>document.getElementById(id);
function esc(s){return s.replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]))}
function fmt(n){if(n<1024)return n+' B';const u=['KB','MB','GB'];let i=-1;do{n/=1024;i++}while(n>=1024&&i<2);return n.toFixed(1)+' '+u[i]}
async function load(p){
  cur=p;
  const r=await fetch('/api/list?path='+encodeURIComponent(p));
  const a=await r.json();
  let h='<a href="#" data-p="">Tệp của tôi</a>',acc='';
  for(const s of (p?p.split('/'):[])){acc=acc?acc+'/'+s:s;h+=' / <a href="#" data-p="'+encodeURIComponent(acc)+'">'+esc(s)+'</a>'}
  $('crumbs').innerHTML=h;
  $('list').innerHTML=a.map(f=>{const fp=p?p+'/'+f.name:f.name;
    return f.dir?'<tr><td>📁 <a href="#" data-p="'+encodeURIComponent(fp)+'">'+esc(f.name)+'</a></td><td class="s"></td></tr>'
               :'<tr><td>📄 <a href="/download?path='+encodeURIComponent(fp)+'">'+esc(f.name)+'</a></td><td class="s">'+fmt(f.size)+'</td></tr>'}).join('')
    ||'<tr><td>Thư mục trống</td><td></td></tr>';
}
document.addEventListener('click',e=>{const a=e.target.closest('a[data-p]');if(a){e.preventDefault();load(decodeURIComponent(a.dataset.p))}});
function up(files){
  let chain=Promise.resolve();
  for(const f of files){chain=chain.then(()=>new Promise(res=>{
    const x=new XMLHttpRequest();
    x.open('POST','/upload?path='+encodeURIComponent(cur)+'&name='+encodeURIComponent(f.name));
    x.upload.onprogress=e=>{if(e.total)$('prog').textContent='Đang tải lên '+f.name+': '+Math.round(e.loaded/e.total*100)+'%'};
    x.onloadend=()=>{$('prog').textContent=(x.status==200?'✅ Đã tải lên ':'❌ Lỗi khi tải ')+f.name;res()};
    x.send(f);
  }))}
  chain.then(()=>load(cur));
}
$('pick').onchange=()=>up($('pick').files);
const d=$('drop');
d.ondragover=e=>{e.preventDefault();d.classList.add('on')};
d.ondragleave=()=>d.classList.remove('on');
d.ondrop=e=>{e.preventDefault();d.classList.remove('on');up(e.dataTransfer.files)};
$('mk').onclick=async()=>{const n=prompt('Tên thư mục mới');if(n){await fetch('/mkdir?path='+encodeURIComponent(cur)+'&name='+encodeURIComponent(n),{method:'POST'});load(cur)}};
load('');
</script></body></html>
"""#
}

struct TransferView: View {
    @EnvironmentObject var store: FileStore
    @ObservedObject private var server = WiFiServer.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 14) {
                        Image(systemName: server.running ? "wifi" : "wifi.slash")
                            .font(.system(size: 54))
                            .foregroundStyle(server.running ? Color.accentColor : Color.secondary)
                        if server.running, let a = server.address {
                            Text("Trên máy tính dùng chung Wi‑Fi, mở trình duyệt và vào địa chỉ:")
                                .font(.subheadline)
                                .multilineTextAlignment(.center)
                            Text("http://\(a):\(String(server.port))")
                                .font(.title3.monospaced().bold())
                                .textSelection(.enabled)
                            Button {
                                UIPasteboard.general.string = "http://\(a):\(String(server.port))"
                                store.show("Đã sao chép địa chỉ")
                            } label: {
                                Label("Sao chép địa chỉ", systemImage: "doc.on.doc")
                            }
                            .font(.footnote)
                        } else if server.running {
                            Text("Chưa thấy địa chỉ Wi‑Fi. Hãy kết nối iPhone vào Wi‑Fi.")
                                .multilineTextAlignment(.center)
                        } else {
                            Text("Chuyển file giữa iPhone và máy tính qua Wi‑Fi, không cần cáp.")
                                .multilineTextAlignment(.center)
                        }
                        Button {
                            if server.running { server.stop() } else { server.start() }
                        } label: {
                            Text(server.running ? "Dừng truyền" : "Bật truyền qua Wi‑Fi")
                                .bold()
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(server.running ? Color.red : Color.accentColor)
                        .controlSize(.large)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                if let e = server.lastEvent {
                    Section("Hoạt động gần nhất") {
                        Text(e).font(.footnote)
                    }
                }
                Section("Lưu ý") {
                    Label("Giữ app mở ở màn hình này trong khi truyền.", systemImage: "iphone")
                    Label("Lần đầu bật, iPhone sẽ hỏi quyền mạng cục bộ. Hãy chọn Cho phép.", systemImage: "lock.shield")
                    Label("Máy tính và iPhone phải dùng cùng một mạng Wi‑Fi.", systemImage: "wifi")
                }
                .font(.footnote)
                Section("Cách khác") {
                    Text("Cắm cáp vào máy tính, mở Finder (Mac) hoặc iTunes (Windows), chọn iPhone → Tệp → Quản Lý Tệp.")
                        .font(.footnote)
                    Text("Trong app Tệp của iPhone: Trên iPhone → Quản Lý Tệp.")
                        .font(.footnote)
                }
            }
            .navigationTitle("Truyền tệp")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                let s = store
                server.onChange = { [weak s] in s?.refresh() }
                if server.running { server.address = WiFiServer.wifiAddress() }
            }
        }
    }
}

// MARK: - Cài đặt

struct SettingsView: View {
    @EnvironmentObject var store: FileStore
    @AppStorage("appearance") private var appearance = 0
    @AppStorage("sortMode") private var sortRaw = SortMode.name.rawValue
    @AppStorage("gridView") private var grid = false
    @AppStorage("appLock") private var appLock = false
    @State private var showTrash = false
    @State private var used: Int64?
    @State private var trashCount = 0

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(v) (\(b))"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Hiển thị") {
                    Picker("Giao diện", selection: $appearance) {
                        Text("Theo hệ thống").tag(0)
                        Text("Sáng").tag(1)
                        Text("Tối").tag(2)
                    }
                    Picker("Sắp xếp", selection: $sortRaw) {
                        ForEach(SortMode.allCases) { m in
                            Text(m.title).tag(m.rawValue)
                        }
                    }
                    Toggle("Xem dạng lưới", isOn: $grid)
                }
                Section {
                    Toggle("Khoá bằng \(AppLock.biometryName)", isOn: Binding(
                        get: { appLock },
                        set: { on in
                            if on {
                                AppLock.verify { ok in if ok { appLock = true } }
                            } else {
                                appLock = false
                            }
                        }))
                } header: {
                    Text("Bảo mật")
                } footer: {
                    Text("Khi bật, mỗi lần mở lại app sẽ cần \(AppLock.biometryName) hoặc mật mã máy.")
                }
                Section("Bộ nhớ") {
                    LabeledContent("File trong app", value: used.map { FileStore.formatSize($0) } ?? "Đang tính…")
                    LabeledContent("Còn trống trên máy", value: store.freeSpace() ?? "—")
                    Button { showTrash = true } label: {
                        LabeledContent("Thùng rác", value: "\(trashCount) mục")
                    }
                    .foregroundStyle(.primary)
                    Button("Xoá bộ nhớ tạm") { clearTemp() }
                }
                Section("Định dạng hỗ trợ") {
                    Text("Giải nén: ZIP, RAR, 7Z, TAR, GZ, BZ2, XZ, ISO, CAB… (cả file chia nhiều phần)")
                    Text("Nén: ZIP (có thể đặt mật khẩu) · Xuất PDF từ ảnh, văn bản, Word, Excel, PowerPoint")
                    Text("Xem: ảnh, video, nhạc, PDF, Word, Excel, PowerPoint, văn bản")
                }
                .font(.footnote)
                Section("Giới thiệu") {
                    LabeledContent("Phiên bản", value: version)
                }
            }
            .navigationTitle("Cài đặt")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showTrash, onDismiss: refreshInfo) {
                TrashView().environmentObject(store)
            }
            .onAppear(perform: refreshInfo)
        }
    }

    private func refreshInfo() {
        trashCount = store.trashEntries().count
        let root = store.root
        Task {
            let r = await Task.detached(priority: .utility) { FileInfoView.folderStats(root) }.value
            await MainActor.run { used = r.0 }
        }
    }

    private func clearTemp() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        for name in (try? fm.contentsOfDirectory(atPath: tmp.path)) ?? [] {
            try? fm.removeItem(at: tmp.appendingPathComponent(name))
        }
        store.show("Đã xoá bộ nhớ tạm")
    }
}
