import PDFKit
import SwiftUI
import UniformTypeIdentifiers

extension PDFToolCatalog {
    static let bookmarks = ToolDefinition(
        id: "pdf.bookmarks",
        category: .pdf,
        title: "編輯書籤",
        subtitle: "新增、修改、刪除書籤（目錄），用縮排表示層級；頁面內容完全不動。",
        symbol: "bookmark",
        badge: "PDF",
        inputTypes: [.pdf],
        inputLabel: "PDF 檔案",
        allowsMultiple: false,
        actionTitle: "儲存書籤",
        keywords: ["bookmark", "outline", "toc", "table of contents", "書籤", "目錄", "大綱"],
        makeSession: { PTBookmarksSession() }
    )
}

/// 書籤的文字格式：一行一個書籤，「標題 | 頁碼」，每縮排兩個空格（或一個 Tab）就是下一層。
enum PTBookmarksText {
    struct ParseError: Error, CustomStringConvertible {
        let line: Int
        let reason: String
        var description: String { "第 \(line) 行：\(reason)" }
    }

    /// 書籤樹 → 文字。沒有頁面的節點借用第一個有頁面的子書籤的頁碼。
    static func firstPage(_ node: PTOutlineNode) -> Int? {
        if let p = node.page { return p }
        for c in node.children { if let p = firstPage(c) { return p } }
        return nil
    }

    static func format(_ nodes: [PTOutlineNode]) -> String {
        var lines: [String] = []
        func walk(_ nodes: [PTOutlineNode], depth: Int) {
            for node in nodes {
                guard let page = firstPage(node) else { walk(node.children, depth: depth); continue }
                lines.append(String(repeating: "  ", count: depth) + displayTitle(node.title) + " | \(page + 1)")
                // parse 最多接受 13 層；更深的壓在最後一層，讀進來的書籤才不會一打開就存不了
                walk(node.children, depth: min(depth + 1, maxDepth))
            }
        }
        walk(nodes, depth: 0)
        return lines.joined(separator: "\n")
    }

    static let maxDepth = 12

    /// 標題裡的換行（含 \r、U+2028、U+2029、U+0085）會在編輯器裡被當成換行重新切開；前面的空白會被誤判成縮排
    static func displayTitle(_ title: String) -> String {
        String(title.unicodeScalars.map { CharacterSet.newlines.contains($0) ? " " : Character($0) }).trimmingCharacters(in: .whitespaces)
    }

    /// 原檔書籤的展開狀態與跳轉位置，以（層級、標題、頁碼）對應；文字格式表達不了這兩項，沒改動的書籤存檔後要保留。
    static func originalAttributes(_ nodes: [PTOutlineNode]) -> [String: [(open: Bool, point: CGPoint?)]] {
        var out: [String: [(open: Bool, point: CGPoint?)]] = [:]
        func walk(_ nodes: [PTOutlineNode], depth: Int) {
            // 跟 format 走法一致，對應鍵才會跟編輯器裡的文字相同
            for node in nodes {
                guard let page = firstPage(node) else { walk(node.children, depth: depth); continue }
                out[key(depth, displayTitle(node.title), page), default: []].append((node.open, node.page == nil ? nil : node.point))
                walk(node.children, depth: min(depth + 1, maxDepth))
            }
        }
        walk(nodes, depth: 0)
        return out
    }

    static func key(_ depth: Int, _ title: String, _ page: Int) -> String { "\(depth)\u{1F}\(page)\u{1F}\(title)" }

    /// 書籤總數（含指向網址、執行動作等文字格式表達不了的）。
    static func totalCount(_ doc: PDFDocument) -> Int {
        func count(_ item: PDFOutline, depth: Int) -> Int {
            guard depth < 16 else { return 0 }
            return (0..<item.numberOfChildren).reduce(0) { sum, i in sum + 1 + (item.child(at: i).map { count($0, depth: depth + 1) } ?? 0) }
        }
        return doc.outlineRoot.map { count($0, depth: 0) } ?? 0
    }

    /// 文字 → (層級, 標題, 頁碼從 0 起算) 的清單。空行略過。
    static func parse(_ text: String, pageCount: Int) throws -> [(depth: Int, title: String, page: Int)] {
        // 輸入上限：介面每次重繪都會重新解析，貼上巨大的文字不能讓畫面卡死
        guard text.utf8.count <= 1_000_000 else { throw ParseError(line: 1, reason: "內容太長（上限約 1 MB）") }
        let rows = text.components(separatedBy: .newlines)
        guard rows.count <= 20_000 else { throw ParseError(line: 20_001, reason: "書籤太多（上限 20000 行）") }
        var out: [(Int, String, Int)] = []
        var previousDepth = -1
        for (i, raw) in rows.enumerated() {
            let number = i + 1
            if raw.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            var indent = 0
            for ch in raw {
                if ch == " " || ch == "　" { indent += 1 } else if ch == "\t" { indent += 2 } else { break }
            }
            let body = raw.trimmingCharacters(in: .whitespaces)
            guard let bar = body.lastIndex(where: { $0 == "|" || $0 == "｜" }) else {
                throw ParseError(line: number, reason: "找不到頁碼，格式是「標題 | 頁碼」")
            }
            let title = body[..<bar].trimmingCharacters(in: .whitespaces)
            guard !title.isEmpty else { throw ParseError(line: number, reason: "標題不能是空的") }
            guard let page = Int(body[body.index(after: bar)...].trimmingCharacters(in: .whitespaces)), page >= 1, page <= pageCount else {
                throw ParseError(line: number, reason: "頁碼要是 1 到 \(pageCount) 的整數")
            }
            let depth = indent / 2
            guard depth <= previousDepth + 1 else { throw ParseError(line: number, reason: "縮排太深，上一層還沒有書籤") }
            guard depth <= maxDepth else { throw ParseError(line: number, reason: "層級太多（最多 \(maxDepth + 1) 層）") }
            previousDepth = depth
            out.append((depth, title, page - 1))
        }
        return out
    }

    /// 清單 → 書籤樹。`original`：原檔書籤的屬性，同樣（層級、標題、頁碼）的書籤沿用原本的展開狀態與位置。
    static func tree(_ items: [(depth: Int, title: String, page: Int)], doc: PDFDocument,
                     original: [String: [(open: Bool, point: CGPoint?)]] = [:]) -> [PTOutlineNode] {
        var original = original
        var roots: [PTOutlineNode] = []
        // 路徑：每一層目前最後一個節點在父節點 children 裡的位置
        func insert(_ node: PTOutlineNode, depth: Int, into list: inout [PTOutlineNode]) {
            if depth == 0 { list.append(node); return }
            guard !list.isEmpty else { list.append(node); return }
            insert(node, depth: depth - 1, into: &list[list.count - 1].children)
        }
        for item in items {
            var node = PTOutline.entry(item.title, page: item.page, doc: doc, sourceIndex: item.page)
            let k = key(item.depth, item.title, item.page)
            if var matches = original[k], !matches.isEmpty {
                let m = matches.removeFirst()
                original[k] = matches
                node.open = m.open
                if let p = m.point { node.point = p }
            }
            insert(node, depth: item.depth, into: &roots)
        }
        return roots
    }
}

final class PTBookmarksSession: PTSession {
    @Published var text = ""
    @Published var loadedFrom: String?
    /// 讀入時無法以文字表示的書籤數（指向網址、執行動作等），存檔後會移除
    @Published var unrepresentable = 0

    override func filesDidChange(_ files: [URL]) {
        super.filesDidChange(files)
        guard files.count == 1, let doc = PDFDocument(url: files[0]), !doc.isLocked else {
            text = ""; loadedFrom = nil; unrepresentable = 0
            return
        }
        // 換了檔案才重新讀入；同一個檔案不要蓋掉使用者正在編輯的內容
        guard loadedFrom != files[0].path else { return }
        loadedFrom = files[0].path
        text = PTBookmarksText.format(PTOutline.nodes(from: doc, map: { $0 }))
        unrepresentable = max(0, PTBookmarksText.totalCount(doc) - text.split(separator: "\n").count)
    }

    /// 目前的內容有什麼問題（格式、頁碼、縮排）；沒問題是 nil。
    var problem: String? {
        guard let count = pageCount else { return nil }
        do { _ = try PTBookmarksText.parse(text, pageCount: count); return nil } catch { return "\(error)" }
    }

    override func validate(_ files: [URL]) -> String? {
        if let reason = super.validate(files) { return reason }
        return problem
    }

    override func optionsView() -> AnyView { AnyView(PTBookmarksOptions(session: self)) }

    override func makeJob() -> ToolJob { Self.job(text: text) }

    nonisolated static func job(text: String) -> ToolJob {
        .perFile { file, context in
            let doc = try PTPDF.open(file)
            let items: [(depth: Int, title: String, page: Int)]
            do { items = try PTBookmarksText.parse(text, pageCount: doc.pageCount) } catch { throw ConversionError.other("\(error)") }
            let tree = PTBookmarksText.tree(items, doc: doc, original: PTBookmarksText.originalAttributes(PTOutline.nodes(from: doc, map: { $0 })))
            context.progress(0.2, "寫入書籤…")
            let tmp = try context.makeWorkDirectory().appendingPathComponent("bookmarks.pdf")
            try PTAssemble.write((0..<doc.pageCount).map { PTPageEntry(doc: doc, index: $0) }, outline: tree, info: PTPDF.info(of: doc), to: tmp, context: context, span: 0.2...0.95)
            context.progress(1, items.isEmpty ? "已移除所有書籤" : "共 \(items.count) 個書籤")
            return [try context.deliver(tmp, as: context.outputName(for: file, tag: "已編輯書籤", ext: "pdf"), for: file)]
        }
    }
}

private struct PTBookmarksOptions: View {
    @ObservedObject var session: PTBookmarksSession

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            OptionNote(text: "一行一個書籤：「標題 | 頁碼」。縮排兩個空格就是上一個書籤的子書籤。全部刪掉再儲存就會移除所有書籤。", systemImage: "info.circle")
            OptionGroup(title: "書籤", systemImage: "list.bullet.indent") {
                VStack(alignment: .leading, spacing: 6) {
                    TextEditor(text: $session.text)
                        .font(.system(.callout, design: .monospaced))
                        .frame(minHeight: 240)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
                    if let count = session.pageCount {
                        Text("共 \(count) 頁").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if session.unrepresentable > 0 {
                OptionNote(text: "原檔有 \(session.unrepresentable) 個書籤指向網址或執行其他動作（不是頁面），無法在這裡編輯，儲存後會移除。", systemImage: "exclamationmark.triangle")
            }
            if let reason = session.problem {
                OptionNote(text: reason, systemImage: "exclamationmark.triangle.fill")
            }
        }
    }
}
