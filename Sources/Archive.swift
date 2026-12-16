import Foundation

enum ArchiveError: LocalizedError, Equatable {
    case open(String)
    case read(String)
    case write(String)
    case needsPassword
    case wrongPassword
    case encryptionUnsupported
    case cancelled

    var errorDescription: String? {
        switch self {
        case .open(let m): return "Không mở được file nén. \(m)"
        case .read(let m): return "Lỗi khi đọc file nén. \(m)"
        case .write(let m): return "Không ghi được file. \(m)"
        case .needsPassword: return "File này cần mật khẩu."
        case .wrongPassword: return "Sai mật khẩu."
        case .encryptionUnsupported: return "File nén này có mật khẩu kiểu chưa được hỗ trợ (RAR/7z có mật khẩu). Chỉ ZIP có mật khẩu là giải được."
        case .cancelled: return "Đã huỷ."
        }
    }
}

struct ArchiveEntry: Identifiable {
    let id: Int
    let path: String
    let isDirectory: Bool
    let size: Int64
}

/// Cờ huỷ dùng chung giữa luồng giao diện và luồng giải nén
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
}

enum ArchiveService {
    static let cancel = CancelFlag()

    static let archiveExtensions: Set<String> = [
        "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "tbz", "tbz2", "xz", "txz",
        "lzma", "z", "iso", "cpio", "cab", "lha", "lzh", "xar", "cbz", "cbr", "cb7",
        "jar", "apk", "ipa", "deb", "001"
    ]
    static let rawExtensions: Set<String> = ["gz", "bz2", "xz", "lzma", "z"]

    static func isArchive(_ url: URL) -> Bool {
        archiveExtensions.contains(url.pathExtension.lowercased())
    }

    /// File nén đơn (vd. ghi-chu.txt.gz) – không phải .tar.gz
    static func isRawCompressed(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard rawExtensions.contains(ext) else { return false }
        let inner = url.deletingPathExtension().pathExtension.lowercased()
        return inner != "tar"
    }

    /// Tên thư mục / file sau khi giải nén
    static func baseName(_ url: URL) -> String {
        let full = url.lastPathComponent
        let lower = full.lowercased()
        for suffix in [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.lzma", ".tar.z"] where lower.hasSuffix(suffix) {
            return String(full.dropLast(suffix.count))
        }
        var name = url.deletingPathExtension().lastPathComponent
        if let r = name.range(of: #"\.part\d+$"#, options: [.regularExpression, .caseInsensitive]) {
            name.removeSubrange(r)
        }
        if url.pathExtension.range(of: #"^\d{3}$"#, options: .regularExpression) != nil {
            name = (name as NSString).deletingPathExtension
        }
        return name.isEmpty ? "Giai nen" : name
    }

    /// Các phần của file nén chia nhỏ (abc.part1.rar, abc.part2.rar… hoặc abc.7z.001, abc.7z.002…)
    static func volumes(for url: URL) -> [URL] {
        let dir = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        let fm = FileManager.default
        guard let siblings = try? fm.contentsOfDirectory(atPath: dir.path) else { return [url] }

        func collect(_ regex: String, prefix: String) -> [URL] {
            let parts = siblings.compactMap { s -> (Int, String)? in
                guard s.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
                let rest = String(s.dropFirst(prefix.count))
                guard let m = rest.range(of: regex, options: [.regularExpression, .caseInsensitive]),
                      m.lowerBound == rest.startIndex, m.upperBound == rest.endIndex else { return nil }
                let digits = rest.filter(\.isNumber)
                guard let n = Int(digits) else { return nil }
                return (n, s)
            }.sorted { $0.0 < $1.0 }
            return parts.map { dir.appendingPathComponent($0.1) }
        }

        if let r = name.range(of: #"\.part\d+\.rar$"#, options: [.regularExpression, .caseInsensitive]) {
            let prefix = String(name[..<r.lowerBound]) + ".part"
            let v = collect(#"\d+\.rar"#, prefix: prefix)
            return v.count > 1 ? v : [url]
        }
        if url.pathExtension.range(of: #"^\d{3}$"#, options: .regularExpression) != nil {
            let prefix = url.deletingPathExtension().lastPathComponent + "."
            let v = collect(#"\d{3}"#, prefix: prefix)
            return v.count > 1 ? v : [url]
        }
        return [url]
    }

    // MARK: - Đọc

    private static func openReader(_ url: URL, password: String?, raw: Bool) throws -> (OpaquePointer, Int64) {
        guard let a = archive_read_new() else { throw ArchiveError.open("") }
        archive_read_support_filter_all(a)
        archive_read_support_format_all(a)
        if raw { archive_read_support_format_raw(a) }
        if let p = password, !p.isEmpty { archive_read_add_passphrase(a, p) }

        let vols = volumes(for: url)
        let total = vols.reduce(Int64(0)) { sum, v in
            let size = (try? v.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + Int64(size)
        }

        var r: Int32
        if vols.count > 1 {
            let dups = vols.map { strdup($0.path) }
            defer { dups.forEach { free($0) } }
            var arr: [UnsafePointer<CChar>?] = dups.map { $0.map { UnsafePointer($0) } }
            arr.append(nil)
            r = arr.withUnsafeMutableBufferPointer { buf in
                archive_read_open_filenames(a, buf.baseAddress, 256 * 1024)
            }
        } else {
            r = archive_read_open_filename(a, url.path, 256 * 1024)
        }
        if r != ARCHIVE_OK {
            let msg = errorString(a)
            archive_read_free(a)
            throw ArchiveError.open(msg)
        }
        return (a, max(total, 1))
    }

    static func errorString(_ a: OpaquePointer) -> String {
        if let p = archive_error_string(a) { return String(cString: p) }
        return ""
    }

    private static func mapError(_ a: OpaquePointer, password: String?) -> ArchiveError {
        let msg = errorString(a)
        let lower = msg.lowercased()
        if lower.contains("unsupported") || lower.contains("not supported") || lower.contains("unavailable") || lower.contains("can't decrypt") {
            if lower.contains("encrypt") || lower.contains("crypt") || lower.contains("passphrase") {
                return .encryptionUnsupported
            }
        }
        if lower.contains("passphrase") || lower.contains("password") || lower.contains("encrypted") || lower.contains("decrypt") {
            if lower.contains("incorrect") || lower.contains("wrong") || (password != nil && !(password ?? "").isEmpty) {
                return .wrongPassword
            }
            return .needsPassword
        }
        return .read(msg)
    }

    static func entryName(_ e: OpaquePointer) -> String {
        if let p = archive_entry_pathname_utf8(e), let s = String(validatingUTF8: p) { return s }
        if let p = archive_entry_pathname(e) {
            if let s = String(validatingUTF8: p) { return s }
            let data = Data(bytes: p, count: strlen(p))
            let cp437 = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue))
            if let s = String(data: data, encoding: String.Encoding(rawValue: cp437)) { return s }
            return String(cString: p)
        }
        return "tep"
    }

    /// Đường dẫn an toàn (bỏ "..", "/" đầu, __MACOSX…)
    static func sanitize(_ path: String) -> String? {
        let parts = path.split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        guard let first = parts.first, first != "__MACOSX" else { return nil }
        if parts.last == ".DS_Store" { return nil }
        _ = first
        return parts.joined(separator: "/")
    }

    static func list(_ url: URL, limit: Int = 2000) throws -> (entries: [ArchiveEntry], truncated: Bool) {
        let raw = isRawCompressed(url)
        let (a, _) = try openReader(url, password: nil, raw: raw)
        defer { archive_read_free(a) }
        var result: [ArchiveEntry] = []
        var entry: OpaquePointer?
        var index = 0
        while true {
            let r = archive_read_next_header(a, &entry)
            if r == ARCHIVE_EOF { break }
            if r < ARCHIVE_WARN { throw mapError(a, password: nil) }
            guard let e = entry else { continue }
            if result.count >= limit { return (result, true) }
            let name = raw ? baseName(url) : entryName(e)
            let type = Int(archive_entry_filetype(e)) & 0o170000
            let isDir = type == 0o040000 || name.hasSuffix("/")
            if let clean = sanitize(name) {
                result.append(ArchiveEntry(id: index, path: clean, isDirectory: isDir, size: archive_entry_size(e)))
                index += 1
            }
            archive_read_data_skip(a)
        }
        return (result, false)
    }

    /// Giải nén. Trả về số file đã ghi.
    @discardableResult
    static func extract(_ url: URL, to dest: URL, rawName: String?, password: String?,
                        progress: @escaping (Double) -> Void) throws -> Int {
        let fm = FileManager.default
        let raw = rawName != nil
        let (a, total) = try openReader(url, password: password, raw: raw)
        defer { archive_read_free(a) }

        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        var entry: OpaquePointer?
        let bufferSize = 256 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        defer { buffer.deallocate() }
        var files = 0
        var lastReported: Int64 = 0
        let step = max(total / 200, 256 * 1024)

        while true {
            let r = archive_read_next_header(a, &entry)
            if r == ARCHIVE_EOF { break }
            if r < ARCHIVE_WARN { throw mapError(a, password: password) }
            guard let e = entry else { continue }

            let name = rawName ?? entryName(e)
            guard let rel = sanitize(name) else { archive_read_data_skip(a); continue }
            let out = dest.appendingPathComponent(rel)
            let type = Int(archive_entry_filetype(e)) & 0o170000

            if type == 0o040000 || name.hasSuffix("/") {
                try fm.createDirectory(at: out, withIntermediateDirectories: true)
                continue
            }
            if type != 0o100000 && type != 0 {   // bỏ qua symlink, thiết bị…
                archive_read_data_skip(a)
                continue
            }

            try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: out.path) { try? fm.removeItem(at: out) }
            guard fm.createFile(atPath: out.path, contents: nil),
                  let handle = FileHandle(forWritingAtPath: out.path) else {
                throw ArchiveError.write(rel)
            }
            do {
                while true {
                    if cancel.isSet { throw ArchiveError.cancelled }
                    let n = archive_read_data(a, buffer, bufferSize)
                    if n == 0 { break }
                    if n < 0 { throw mapError(a, password: password) }
                    handle.write(Data(bytes: buffer, count: n))
                    let done = archive_filter_bytes(a, -1)
                    if done - lastReported >= step {
                        lastReported = done
                        progress(min(Double(done) / Double(total), 1))
                    }
                }
                try? handle.close()
            } catch {
                try? handle.close()
                try? fm.removeItem(at: out)
                throw error
            }
            files += 1
        }
        progress(1)
        return files
    }

    // MARK: - Nén ZIP

    static func zip(_ items: [URL], to out: URL, password: String? = nil, progress: @escaping (Double) -> Void) throws {
        let fm = FileManager.default
        // Gom danh sách (url, đường dẫn trong zip, là thư mục)
        var list: [(URL, String, Bool)] = []
        var totalBytes: Int64 = 0
        for item in items {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: item.path, isDirectory: &isDir) else { continue }
            let top = item.lastPathComponent
            list.append((item, top, isDir.boolValue))
            if isDir.boolValue {
                let subs = (try? fm.subpathsOfDirectory(atPath: item.path)) ?? []
                for sub in subs.sorted() {
                    let child = item.appendingPathComponent(sub)
                    var d: ObjCBool = false
                    fm.fileExists(atPath: child.path, isDirectory: &d)
                    if child.lastPathComponent == ".DS_Store" { continue }
                    list.append((child, top + "/" + sub, d.boolValue))
                    if !d.boolValue { totalBytes += fileSize(child) }
                }
            } else {
                totalBytes += fileSize(item)
            }
        }

        guard let a = archive_write_new() else { throw ArchiveError.write("") }
        defer { archive_write_free(a) }
        archive_write_set_format_zip(a)
        if let pw = password, !pw.isEmpty {
            // Mã hoá kiểu truyền thống để mở được trên Windows, macOS, WinRAR, 7-Zip
            guard archive_write_set_options(a, "zip:encryption=zipcrypt") == ARCHIVE_OK,
                  archive_write_set_passphrase(a, pw) == ARCHIVE_OK else {
                throw ArchiveError.write("Không đặt được mật khẩu: \(errorString(a))")
            }
        }
        guard archive_write_open_filename(a, out.path) == ARCHIVE_OK else {
            throw ArchiveError.write(errorString(a))
        }

        let bufferSize = 256 * 1024
        var written: Int64 = 0
        for (url, rel, isDir) in list {
            guard let e = archive_entry_new() else { continue }
            defer { archive_entry_free(e) }
            _ = archive_entry_update_pathname_utf8(e, isDir ? rel + "/" : rel)
            archive_entry_set_filetype(e, isDir ? 0o040000 : 0o100000)
            archive_entry_set_perm(e, isDir ? 0o755 : 0o644)
            let size = isDir ? 0 : fileSize(url)
            archive_entry_set_size(e, size)
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            archive_entry_set_mtime(e, time_t(mtime.timeIntervalSince1970), 0)

            let hr = archive_write_header(a, e)
            if hr < ARCHIVE_WARN { throw ArchiveError.write(errorString(a)) }
            if isDir { continue }

            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            while true {
                if cancel.isSet { throw ArchiveError.cancelled }
                let data = handle.readData(ofLength: bufferSize)
                if data.isEmpty { break }
                let n = data.withUnsafeBytes { buf in
                    archive_write_data(a, buf.baseAddress, buf.count)
                }
                if n < 0 { throw ArchiveError.write(errorString(a)) }
                written += Int64(data.count)
                if totalBytes > 0 { progress(min(Double(written) / Double(totalBytes), 1)) }
            }
        }
        if archive_write_close(a) != ARCHIVE_OK {
            throw ArchiveError.write(errorString(a))
        }
        progress(1)
    }

    static func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
}
