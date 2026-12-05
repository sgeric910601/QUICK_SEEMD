import PDFKit
import SwiftUI
import UniformTypeIdentifiers

extension PDFToolCatalog {
    static let attachments = ToolDefinition(
        id: "pdf.attachments",
        category: .pdf,
        title: "附件（擷取／移除）",
        subtitle: "取出藏在 PDF 裡的附件檔案，或把所有附件移除；附件常常是你沒注意到的額外資料。",
        symbol: "paperclip",
        badge: "PDF",
        inputTypes: [.pdf],
        inputLabel: "PDF 檔案",
        actionTitle: "處理附件",
        keywords: ["attachment", "embedded file", "portfolio", "附件", "內嵌檔案", "夾帶", "回形針"],
        makeSession: { PTAttachmentsSession() }
    )
}

struct PTAttachment: Sendable {
    let name: String
    let data: Data
    /// 取不出內容的原因（解碼失敗、超過總量上限）；nil 表示正常。保留這一項，才不會靜默消失或被說成「沒有附件」。
    var skipped: String? = nil
}

enum PTAttachments {
    /// 讀出 PDF 裡所有內嵌附件：目錄名稱樹的內嵌檔案，以及頁面上的檔案附件註解。同一個附件只算一次。
    /// withData 為 false 時只讀名稱（不複製內容，列出清單用）。total 超過 maxBytes 就停止。
    static func list(_ doc: CGPDFDocument, withData: Bool = true, maxBytes: Int = 400_000_000) -> [PTAttachment] {
        var found: [PTAttachment] = []
        var total = 0

        func text(_ dict: CGPDFDictionaryRef, _ key: String) -> String? {
            var s: CGPDFStringRef?
            guard CGPDFDictionaryGetString(dict, key, &s), let s, let t = CGPDFStringCopyTextString(s) else { return nil }
            return t as String
        }

        var seenStreams = Set<OpaquePointer>()
        var visited = Set<OpaquePointer>()
        var nodes = 0

        func add(_ spec: CGPDFDictionaryRef) {
            let name = text(spec, "UF") ?? text(spec, "F") ?? "attachment"
            var ef: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(spec, "EF", &ef), let ef else { return }
            var stream: CGPDFStreamRef?
            guard CGPDFDictionaryGetStream(ef, "UF", &stream) || CGPDFDictionaryGetStream(ef, "F", &stream), let stream else { return }
            // 同一個內嵌串流被名稱樹和註解各引用（或被惡意重複引用）時只處理一次，而且要在解壓之前判斷
            guard seenStreams.insert(stream.rawValue).inserted, found.count < 2000 else { return }
            var data = Data()
            if withData {
                var format = CGPDFDataFormat.raw
                guard let copy = CGPDFStreamCopyData(stream, &format) else {
                    found.append(PTAttachment(name: name, data: Data(), skipped: "內容無法解碼"))
                    return
                }
                data = copy as Data
                // 壓縮資料壞掉時 CoreGraphics 不回傳 nil，而是回傳空的資料：宣告有內容卻解出 0 位元組，就是解碼失敗，
                // 不能存成一個空檔案假裝成功
                var declared: CGPDFInteger = 0
                if data.isEmpty, let dict = CGPDFStreamGetDictionary(stream), CGPDFDictionaryGetInteger(dict, "Length", &declared), declared > 0 {
                    found.append(PTAttachment(name: name, data: Data(), skipped: "內容無法解碼"))
                    return
                }
                guard total + data.count <= maxBytes else {
                    found.append(PTAttachment(name: name, data: Data(), skipped: "附件總量超過上限"))
                    return
                }
                total += data.count
            }
            found.append(PTAttachment(name: name, data: data))
        }

        func walk(_ node: CGPDFDictionaryRef, depth: Int) {
            // 名稱樹的 Kids 可以互相指或指向同一個節點：記錄走過的節點，並限制總數，避免指數爆量
            guard depth < 16, visited.insert(node.rawValue).inserted, nodes < 5000 else { return }
            nodes += 1
            var names: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(node, "Names", &names), let names {
                var i = 0
                while i + 1 < min(CGPDFArrayGetCount(names), 20_000) {
                    var spec: CGPDFDictionaryRef?
                    if CGPDFArrayGetDictionary(names, i + 1, &spec), let spec { add(spec) }
                    i += 2
                }
            }
            var kids: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(node, "Kids", &kids), let kids {
                for i in 0..<min(CGPDFArrayGetCount(kids), 5000) {
                    var kid: CGPDFDictionaryRef?
                    if CGPDFArrayGetDictionary(kids, i, &kid), let kid { walk(kid, depth: depth + 1) }
                }
            }
        }

        if let catalog = doc.catalog {
            var names: CGPDFDictionaryRef?
            var tree: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(catalog, "Names", &names), let names, CGPDFDictionaryGetDictionary(names, "EmbeddedFiles", &tree), let tree {
                walk(tree, depth: 0)
            }
        }
        if doc.numberOfPages > 0 {
            for p in 1...doc.numberOfPages {
                guard let page = doc.page(at: p), let dict = page.dictionary else { continue }
                var annots: CGPDFArrayRef?
                guard CGPDFDictionaryGetArray(dict, "Annots", &annots), let annots else { continue }
                for i in 0..<min(CGPDFArrayGetCount(annots), 2000) {
                    var a: CGPDFDictionaryRef?
                    var subtype: UnsafePointer<Int8>?
                    var fs: CGPDFDictionaryRef?
                    guard CGPDFArrayGetDictionary(annots, i, &a), let a, CGPDFDictionaryGetName(a, "Subtype", &subtype), let subtype,
                          String(cString: subtype) == "FileAttachment", CGPDFDictionaryGetDictionary(a, "FS", &fs), let fs else { continue }
                    add(fs)
                }
            }
        }
        return found
    }

    /// 輸出檔裡還有沒有內嵌檔案的痕跡（/EF、/AF、/EmbeddedFile）。字典是明碼寫出的，直接掃描位元組：
    /// 附件也可能掛在頁面的 /AF、其他註解或別的物件上，名稱樹與檔案附件註解的檢查看不到。
    static func hasEmbeddedFileMarkers(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), let text = String(data: data, encoding: .isoLatin1) else { return true }
        return dictionaryText(text).range(of: #"/(EF|AF|EmbeddedFiles?)(?![A-Za-z0-9])"#, options: .regularExpression) != nil
    }

    /// 去掉串流內容，只留下物件字典。壓縮過的圖片接近隨機位元組，10 MB 就很可能偶然出現「/EF」而誤判。
    /// 只跳過 PTPDFWriter 寫出的「/Length N >>\nstream\n」：輸入檔的字串都寫成十六進位或不含換行，偽造不出這段標記；
    /// 其他格式（備援路徑）不跳過，維持整檔掃描。
    static func dictionaryText(_ text: String) -> String {
        let ns = text as NSString
        guard let regex = try? NSRegularExpression(pattern: #"/Length (\d+) >>\nstream\n"#) else { return text }
        var out = ""
        var pos = 0
        for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) where m.range.location >= pos {
            guard let length = Int(ns.substring(with: m.range(at: 1))) else { continue }
            let dataStart = m.range.location + m.range.length
            out += ns.substring(with: NSRange(location: pos, length: dataStart - pos))
            pos = dataStart + min(length, ns.length - dataStart)
        }
        return out + ns.substring(from: pos)
    }

    /// 附件的名字來自檔案作者，不能信任：去掉路徑、控制字元、開頭的點，限制長度。
    static func safeName(_ raw: String, index: Int) -> String {
        var name = raw.replacingOccurrences(of: "\\", with: "/").components(separatedBy: "/").last ?? ""
        // 控制字元、不合法字元，以及格式字元（例如 U+202E 會讓副檔名看起來是別的）
        name = String(name.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F && $0.properties.generalCategory != .format && !"<>:\"|?*".unicodeScalars.contains($0) })
        // 全形、em space 這類空白換成一般空白再合併：「報價.pdf\u{2003}\u{2003}.terminal」不能把真正的副檔名藏在一長段空白後面
        name = String(String.UnicodeScalarView(name.unicodeScalars.map {
            [.spaceSeparator, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) ? " " : $0
        }))
        while name.contains("  ") { name = name.replacingOccurrences(of: "  ", with: " ") }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        if name.isEmpty { name = "附件\(index + 1)" }
        // 檔名上限是 255 個位元組（中文一個字 3 位元組），留空間給前綴
        if name.utf8.count > 120 {
            let ext = (name as NSString).pathExtension
            let keepExt = !ext.isEmpty && ext.utf8.count <= 12
            let room = 120 - (keepExt ? ext.utf8.count + 1 : 0)
            var stem = ""
            for ch in (name as NSString).deletingPathExtension { if (stem + String(ch)).utf8.count > room { break }; stem.append(ch) }
            name = keepExt ? stem + "." + ext : stem
        }
        return name
    }

    /// 擷取出來的附件不可信：加上隔離標記，之後雙擊開啟時 Gatekeeper 才會檢查（.app、.pkg、.dmg 之類）。失敗就算了。
    static func quarantine(_ url: URL) {
        let value = "0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));QUICK_SEEMD;"
        _ = value.withCString { setxattr(url.path, "com.apple.quarantine", $0, strlen($0), 0, 0) }
    }
}

enum PTAttachmentMode: String, Sendable { case extract, remove }

final class PTAttachmentsSession: PTSession {
    @Published var mode: PTAttachmentMode = .extract
    @Published var names: [String] = []

    override func filesDidChange(_ files: [URL]) {
        super.filesDidChange(files)
        guard files.count == 1, let doc = PDFDocument(url: files[0]), !doc.isLocked, let cg = doc.documentRef else { names = []; return }
        names = PTAttachments.list(cg, withData: false).enumerated().map { PTAttachments.safeName($0.element.name, index: $0.offset) }
    }

    override func optionsView() -> AnyView { AnyView(PTAttachmentsOptions(session: self)) }

    override func makeJob() -> ToolJob { Self.job(mode: mode) }

    nonisolated static func job(mode: PTAttachmentMode) -> ToolJob {
        .perFile { file, context in
            let doc = try PTPDF.open(file)
            guard let cg = doc.documentRef else { throw ConversionError.unreadable(file.lastPathComponent) }
            // 移除模式只需要知道有沒有、有幾個，不必把內容載進記憶體
            let items = PTAttachments.list(cg, withData: mode == .extract)
            guard !items.isEmpty else { throw ConversionError.emptyContent("「\(file.lastPathComponent)」沒有內嵌附件。") }
            switch mode {
            case .extract:
                let dir = try context.makeWorkDirectory()
                var outputs: [URL] = []
                var used = Set<String>()
                var skipped: [String] = []
                for (i, item) in items.enumerated() {
                    try context.checkCancellation()
                    if let reason = item.skipped { skipped.append("「\(item.name)」\(reason)"); continue }
                    context.progress(Double(i) / Double(items.count) * 0.9, "取出「\(item.name)」…")
                    var name = PTAttachments.safeName(item.name, index: i)
                    if !used.insert(name.lowercased()).inserted { name = "\(i + 1)-\(name)" }
                    let tmp = dir.appendingPathComponent("a-\(i)")
                    try item.data.write(to: tmp)
                    // 整個檔名不能超過 255 位元組（加編號留餘地）：原檔名太長就截短原檔名那段
                    var base = ""
                    let room = 240 - "-附件-".utf8.count - name.utf8.count
                    for ch in CVFileNaming.baseName(of: file) {
                        guard base.utf8.count + String(ch).utf8.count <= room else { break }
                        base.append(ch)
                    }
                    let out = try context.deliver(tmp, as: "\(base)-附件-\(name)", for: file)
                    PTAttachments.quarantine(out)
                    outputs.append(out)
                }
                guard !outputs.isEmpty else {
                    throw ConversionError.unreadable("附件都取不出來：" + skipped.joined(separator: "；"))
                }
                context.progress(1, "取出 \(outputs.count) 個附件（只存成檔案，沒有開啟）" + (skipped.isEmpty ? "" : "；略過 " + skipped.joined(separator: "；")))
                return outputs
            case .remove:
                let tmp = try context.makeWorkDirectory().appendingPathComponent("no-attachments.pdf")
                try PTAssemble.write((0..<doc.pageCount).map { PTPageEntry(doc: doc, index: $0) }, outline: PTOutline.nodes(from: doc, map: { $0 }),
                                     info: PTPDF.info(of: doc), to: tmp, context: context, span: 0.1...0.9, dropAttachments: true)
                // 改用備援路徑寫出時附件可能還在：存檔前再讀一次確認
                guard let check = PDFDocument(url: tmp)?.documentRef, PTAttachments.list(check, withData: false).isEmpty,
                      !PTAttachments.hasEmbeddedFileMarkers(tmp) else {
                    try? FileManager.default.removeItem(at: tmp)
                    throw ConversionError.other("附件沒有完全移除（可能有掛在頁面或其他物件上的特殊附件），為了安全沒有儲存。")
                }
                context.progress(1, "已移除 \(items.count) 個附件")
                return [try context.deliver(tmp, as: context.outputName(for: file, tag: "已移除附件", ext: "pdf"), for: file)]
            }
        }
    }
}

private struct PTAttachmentsOptions: View {
    @ObservedObject var session: PTAttachmentsSession

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if session.pageCount != nil {
                if session.names.isEmpty {
                    OptionNote(text: "這份 PDF 裡沒有內嵌附件。", systemImage: "checkmark.circle")
                } else {
                    OptionNote(text: "找到 \(session.names.count) 個附件：" + session.names.prefix(6).joined(separator: "、") + (session.names.count > 6 ? " 等" : ""), systemImage: "paperclip")
                }
            }
            OptionGroup(title: "要做什麼", systemImage: "paperclip") {
                ChoiceCards(selection: $session.mode, choices: [
                    OptionChoice(value: .extract, title: "取出附件", subtitle: "存成獨立的檔案", systemImage: "square.and.arrow.up"),
                    OptionChoice(value: .remove, title: "移除所有附件", subtitle: "另存成沒有附件的 PDF", systemImage: "trash"),
                ])
            }
            OptionNote(text: "附件可能是惡意檔案。這個工具只會把它存成檔案，不會開啟或執行；請先確認來源再打開。", systemImage: "exclamationmark.shield")
        }
    }
}
