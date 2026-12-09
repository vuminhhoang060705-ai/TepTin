import UIKit
import PDFKit
import WebKit
import ImageIO

enum PDFExportError: LocalizedError {
    case unsupported(String)
    case failed(String)
    case locked(String)
    case nothing

    var errorDescription: String? {
        switch self {
        case .unsupported(let n): return "Chưa hỗ trợ chuyển \"\(n)\" sang PDF."
        case .failed(let n): return "Không chuyển được \"\(n)\" sang PDF."
        case .locked(let n): return "File PDF \"\(n)\" đang bị khoá mật khẩu."
        case .nothing: return "Không có file nào chuyển được sang PDF."
        }
    }
}

/// Chuyển ảnh, văn bản, trang web, Word/Excel/PowerPoint… sang PDF và ghép thành một file.
@MainActor
final class PDFExporter: NSObject, WKNavigationDelegate {
    static let a4 = CGSize(width: 595.2, height: 841.8)

    nonisolated static let imageExts: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "bmp", "tif", "tiff"]
    nonisolated static let textExts: Set<String> = ["txt", "md", "json", "xml", "log", "csv", "css", "js", "swift", "py", "yml", "yaml", "ini", "srt", "c", "h", "java", "kt", "sql"]
    nonisolated static let htmlExts: Set<String> = ["html", "htm", "xhtml"]
    nonisolated static let richExts: Set<String> = ["rtf"]
    nonisolated static let officeExts: Set<String> = ["doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key"]

    nonisolated static func canExport(_ url: URL) -> Bool {
        let e = url.pathExtension.lowercased()
        return e == "pdf" || imageExts.contains(e) || textExts.contains(e) || htmlExts.contains(e)
            || richExts.contains(e) || officeExts.contains(e)
    }

    private var webView: WKWebView?
    private var loadContinuation: CheckedContinuation<Void, Never>?

    /// Ghép tất cả thành một PDF
    func export(_ urls: [URL], progress: (Double) -> Void) async throws -> Data {
        let output = PDFDocument()
        var lastError: Error?
        for (i, url) in urls.enumerated() {
            do {
                let data = try await pdfData(for: url)
                guard let doc = PDFDocument(data: data) else { throw PDFExportError.failed(url.lastPathComponent) }
                if doc.isLocked { throw PDFExportError.locked(url.lastPathComponent) }
                for p in 0..<doc.pageCount {
                    if let page = doc.page(at: p)?.copy() as? PDFPage {
                        output.insert(page, at: output.pageCount)
                    }
                }
            } catch {
                lastError = error
                if urls.count == 1 { throw error }
            }
            progress(Double(i + 1) / Double(urls.count))
            await Task.yield()
        }
        guard output.pageCount > 0, let data = output.dataRepresentation() else {
            throw lastError ?? PDFExportError.nothing
        }
        return data
    }

    private func pdfData(for url: URL) async throws -> Data {
        let e = url.pathExtension.lowercased()
        let name = url.lastPathComponent
        if e == "pdf" {
            guard let d = try? Data(contentsOf: url) else { throw PDFExportError.failed(name) }
            return d
        }
        if Self.imageExts.contains(e) { return try imagePDF(url) }
        if Self.textExts.contains(e) { return try textPDF(url) }
        if Self.richExts.contains(e) {
            guard let attr = try? NSAttributedString(url: url, options: [:], documentAttributes: nil) else {
                throw PDFExportError.failed(name)
            }
            return Self.paginate(UISimpleTextPrintFormatter(attributedText: attr))
        }
        if Self.htmlExts.contains(e) {
            let wv = await loadWeb(url, width: Self.a4.width)
            defer { cleanupWeb() }
            return Self.paginate(wv.viewPrintFormatter())
        }
        if Self.officeExts.contains(e) {
            let wv = await loadWeb(url, width: 820)
            defer { cleanupWeb() }
            let tall = try await createPDF(wv)
            return Self.slice(tall) ?? tall
        }
        throw PDFExportError.unsupported(name)
    }

    // MARK: Ảnh

    private func imagePDF(_ url: URL) throws -> Data {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2400
        ]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw PDFExportError.failed(url.lastPathComponent)
        }
        let img = UIImage(cgImage: cg)
        let landscape = img.size.width > img.size.height
        let size = landscape ? CGSize(width: Self.a4.height, height: Self.a4.width) : Self.a4
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: size))
        return renderer.pdfData { ctx in
            ctx.beginPage()
            let area = CGRect(origin: .zero, size: size).insetBy(dx: 18, dy: 18)
            let s = min(area.width / img.size.width, area.height / img.size.height)
            let w = img.size.width * s, h = img.size.height * s
            img.draw(in: CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h))
        }
    }

    // MARK: Văn bản

    private func textPDF(_ url: URL) throws -> Data {
        var text: String
        var enc = String.Encoding.utf8
        if let s = try? String(contentsOf: url, usedEncoding: &enc) {
            text = s
        } else if let d = try? Data(contentsOf: url) {
            text = String(decoding: d, as: UTF8.self)
        } else {
            throw PDFExportError.failed(url.lastPathComponent)
        }
        if text.isEmpty { text = " " }
        let f = UISimpleTextPrintFormatter(text: text)
        let code: Set<String> = ["json", "xml", "css", "js", "swift", "py", "yml", "yaml", "c", "h", "java", "kt", "sql", "csv", "log"]
        f.font = code.contains(url.pathExtension.lowercased())
            ? UIFont.monospacedSystemFont(ofSize: 9, weight: .regular)
            : UIFont.systemFont(ofSize: 11)
        return Self.paginate(f)
    }

    // MARK: Chia trang khổ A4

    static func paginate(_ formatter: UIPrintFormatter) -> Data {
        let renderer = UIPrintPageRenderer()
        renderer.addPrintFormatter(formatter, startingAtPageAt: 0)
        let paper = CGRect(origin: .zero, size: a4)
        let printable = paper.insetBy(dx: 40, dy: 40)
        renderer.setValue(NSValue(cgRect: paper), forKey: "paperRect")
        renderer.setValue(NSValue(cgRect: printable), forKey: "printableRect")

        let data = NSMutableData()
        UIGraphicsBeginPDFContextToData(data, paper, nil)
        let pages = max(renderer.numberOfPages, 1)
        renderer.prepare(forDrawingPages: NSRange(location: 0, length: pages))
        let bounds = UIGraphicsGetPDFContextBounds()
        for i in 0..<pages {
            UIGraphicsBeginPDFPage()
            renderer.drawPage(at: i, in: bounds)
        }
        UIGraphicsEndPDFContext()
        return data as Data
    }

    /// Cắt một trang PDF rất dài thành nhiều trang A4
    static func slice(_ data: Data) -> Data? {
        guard let provider = CGDataProvider(data: data as CFData),
              let doc = CGPDFDocument(provider), doc.numberOfPages == 1,
              let page = doc.page(at: 1) else { return nil }
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let scale = a4.width / box.width
        let sliceH = a4.height / scale
        if box.height <= sliceH * 1.02 { return nil }
        let count = Int(ceil(box.height / sliceH))
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: a4))
        return renderer.pdfData { ctx in
            for i in 0..<count {
                ctx.beginPage()
                let c = ctx.cgContext
                c.saveGState()
                c.translateBy(x: 0, y: a4.height)
                c.scaleBy(x: scale, y: -scale)
                c.translateBy(x: -box.minX, y: -(box.height - CGFloat(i + 1) * sliceH) - box.minY)
                c.drawPDFPage(page)
                c.restoreGState()
            }
        }
    }

    // MARK: WebView (HTML, Word, Excel, PowerPoint)

    private func loadWeb(_ url: URL, width: CGFloat) async -> WKWebView {
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: 1100))
        wv.navigationDelegate = self
        wv.alpha = 0.01
        wv.isUserInteractionEnabled = false
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.windows.first(where: { $0.isKeyWindow }) }
            .first
        window?.insertSubview(wv, at: 0)
        webView = wv

        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            loadContinuation = c
            wv.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                self?.finishLoading()
            }
        }
        // Đợi trang vẽ xong
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        return wv
    }

    private func finishLoading() {
        loadContinuation?.resume()
        loadContinuation = nil
    }

    private func cleanupWeb() {
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
    }

    private func createPDF(_ wv: WKWebView) async throws -> Data {
        let config = WKPDFConfiguration()
        let size = wv.scrollView.contentSize
        if size.height > 20 && size.width > 20 {
            config.rect = CGRect(origin: .zero, size: size)
        }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
            wv.createPDF(configuration: config) { result in
                c.resume(with: result)
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishLoading()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishLoading()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoading()
    }
}

// MARK: - Xuất PDF từ trình quản lý tệp

extension FileStore {
    func exportPDF(_ urls: [URL], in dir: URL) {
        let files = urls.filter { !isDirectory($0) && PDFExporter.canExport($0) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard !files.isEmpty else {
            show("Không có file nào chuyển được sang PDF")
            return
        }
        let name = files.count == 1 ? files[0].deletingPathExtension().lastPathComponent : "Tai lieu"
        let out = uniqueURL(dir.appendingPathComponent(name + ".pdf"), isDirectory: false)
        busy = files.count > 1 ? "Đang ghép \(files.count) file thành PDF…" : "Đang xuất PDF…"
        progress = files.count > 1 ? 0 : nil
        UIApplication.shared.isIdleTimerDisabled = true
        Task { @MainActor in
            do {
                let exporter = PDFExporter()
                let data = try await exporter.export(files) { p in
                    if files.count > 1 { self.progress = p }
                }
                try data.write(to: out)
                self.show("Đã tạo \(out.lastPathComponent)")
            } catch {
                self.show(error.localizedDescription)
            }
            self.busy = nil
            self.progress = nil
            UIApplication.shared.isIdleTimerDisabled = false
            self.refresh()
        }
    }
}
