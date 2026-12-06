import PDFKit
import SwiftUI
import UniformTypeIdentifiers

extension OfficeToolCatalog {
    static let tablesToCSV = ToolDefinition(
        id: "pdf.tables-to-csv",
        category: .pdf,
        title: "擷取表格（CSV）",
        subtitle: "找出 PDF 裡的表格，存成可以用 Excel、試算表開啟的 CSV；有框線的表格連合併儲存格都能對應。",
        symbol: "tablecells",
        badge: "CSV",
        inputTypes: [.pdf],
        inputLabel: "PDF 檔案",
        actionTitle: "擷取表格",
        keywords: ["table", "csv", "extract", "表格", "擷取", "試算表", "excel"],
        quickActions: [
            "pdf.tables-csv": { OTTablesSession.job(pages: "", combine: false) },
        ],
        makeSession: { OTTablesSession() }
    )
}

/// 一張表格轉成 CSV 用的列。合併儲存格的文字放在左上角那格，其餘留空。
enum OTTableCSV {
    static func rows(_ table: OTTable) -> [[String]] {
        table.cells.map { row in
            row.map { cell in
                OTLayout.readingOrder(cell).map(\.text).joined(separator: " ")
                    .replacingOccurrences(of: "\t", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    /// 試算表會把 = + - @ 開頭的儲存格當公式執行（外洩資料、DDE）。PDF 裡的文字不可信，這類字串前面加一個單引號，
    /// 試算表會把它當一般文字（單引號本身不顯示）。純數字（含千分位、百分比、正負號）不受影響。
    static func neutralized(_ s: String) -> String {
        guard let first = s.first, "=+-@\t\r".contains(first) else { return s }
        if s.range(of: #"^[+-]?[0-9][0-9,]*(\.[0-9]+)?%?$"#, options: .regularExpression) != nil { return s }
        return "'" + s
    }

    /// 依 RFC 4180 逸出：含逗號、雙引號、換行的欄位用雙引號包起來。
    static func field(_ raw: String) -> String {
        let s = neutralized(raw)
        return s.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
    }

    /// UTF-8 並加上 BOM：Excel 才不會把中文開成亂碼。
    static func data(_ rows: [[String]]) -> Data {
        var out = Data([0xEF, 0xBB, 0xBF])
        out.append(Data(rows.map { $0.map(field).joined(separator: ",") }.joined(separator: "\r\n").utf8))
        out.append(Data("\r\n".utf8))
        return out
    }

    /// 一頁裡的所有表格（框線表格與對齊表格）。
    static func tables(on page: PDFPage) throws -> [OTTable] {
        let text = try OTPDFText.pageText(page, ocr: false)
        return OTLayout.blocks(text).compactMap { if case .table(let t) = $0 { return t } else { return nil } }
    }
}

final class OTTablesSession: PTSession {
    @Published var pages = ""
    @Published var combine = false

    override func validate(_ files: [URL]) -> String? {
        if let reason = super.validate(files) { return reason }
        if let count = pageCount, PageRange.parse(pages, pageCount: count) == nil { return "頁碼範圍不正確" }
        return nil
    }

    override func optionsView() -> AnyView { AnyView(OTTablesOptions(session: self)) }

    override func makeJob() -> ToolJob { Self.job(pages: pages, combine: combine) }

    nonisolated static func job(pages: String, combine: Bool) -> ToolJob {
        ToolJob { files, context in
            var outputs: [URL] = []
            var skipped: [String] = []
            for (fi, file) in files.enumerated() {
                try context.checkCancellation()
                let sub = context.segment(fi, of: files.count)
                let doc = try OTPDFText.open(file)
                let list = try PTPDF.pages(pages, count: doc.pageCount, file: file)
                // (頁碼, 第幾張, 列)
                var found: [(page: Int, index: Int, rows: [[String]])] = []
                var hasText = false
                for (i, n) in list.enumerated() {
                    try sub.checkCancellation()
                    sub.progress(Double(i) / Double(list.count) * 0.8, "分析第 \(n) 頁…（\(i + 1)/\(list.count)）")
                    guard let page = doc.page(at: n - 1) else { continue }
                    if !(page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { hasText = true }
                    let tables = try autoreleasepool { try OTTableCSV.tables(on: page) }
                    for (k, t) in tables.enumerated() {
                        let rows = OTTableCSV.rows(t)
                        if rows.contains(where: { $0.contains { !$0.isEmpty } }) { found.append((n, k + 1, rows)) }
                    }
                }
                guard !found.isEmpty else {
                    let reason = hasText ? "「\(file.lastPathComponent)」找不到表格。" : "「\(file.lastPathComponent)」沒有文字層（可能是掃描檔），請先用「轉成可搜尋的 PDF（OCR）」。"
                    // 多個檔案時略過這一個繼續做，已經寫出的 CSV 才不會跟著一個失敗訊息
                    guard files.count > 1 else { throw ConversionError.emptyContent(reason) }
                    skipped.append(reason)
                    continue
                }
                sub.progress(0.85, "寫入 CSV…")
                let dir = try sub.makeWorkDirectory()
                if combine {
                    // 全部放進同一個檔案：表格之間空一列
                    var rows: [[String]] = []
                    for (k, t) in found.enumerated() {
                        if k > 0 { rows.append([]) }
                        rows += t.rows
                    }
                    let tmp = dir.appendingPathComponent("tables.csv")
                    try OTTableCSV.data(rows).write(to: tmp)
                    outputs.append(try sub.deliver(tmp, as: sub.outputName(for: file, tag: "表格", ext: "csv"), for: file))
                } else {
                    for t in found {
                        let multiple = found.filter { $0.page == t.page }.count > 1
                        let tag = multiple ? "第\(t.page)頁-表格\(t.index)" : "第\(t.page)頁-表格"
                        let tmp = dir.appendingPathComponent("t-\(t.page)-\(t.index).csv")
                        try OTTableCSV.data(t.rows).write(to: tmp)
                        outputs.append(try sub.deliver(tmp, as: sub.outputName(for: file, tag: tag, ext: "csv"), for: file))
                    }
                }
                sub.progress(1, "找到 \(found.count) 張表格")
            }
            guard !outputs.isEmpty else { throw ConversionError.emptyContent(skipped.joined(separator: "\n")) }
            if !skipped.isEmpty { context.progress(1, "已略過 \(skipped.count) 個檔案：" + skipped.joined(separator: "；")) }
            return outputs
        }
    }
}

private struct OTTablesOptions: View {
    @ObservedObject var session: OTTablesSession

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            OptionNote(text: "只讀有文字層的 PDF。有框線的表格以框線為準（含合併儲存格）；沒有框線的表格依文字對齊判斷，複雜的版面請檢查結果。以 = + - @ 開頭的文字會在前面加一個單引號，避免試算表把它當公式執行。", systemImage: "info.circle")
            OptionGroup(title: "頁面", systemImage: "doc.on.doc") {
                PageRangeField(title: "要擷取的頁面", text: $session.pages, pageCount: session.pageCount)
            }
            OptionGroup(title: "輸出", systemImage: "square.and.arrow.down") {
                OptionToggle(title: "全部放進同一個 CSV", subtitle: "預設每張表格一個檔案；打開後所有表格依序放在一起，表格之間空一列。", isOn: $session.combine)
            }
        }
    }
}
