import PDFKit
import SwiftUI
import UniformTypeIdentifiers

extension PDFToolCatalog {
    static let repair = ToolDefinition(
        id: "pdf.repair",
        category: .pdf,
        title: "修復 PDF",
        subtitle: "把結構損壞、有些閱讀器打不開的 PDF，把讀得出來的頁面重新整理成完整的檔案。",
        symbol: "wrench.and.screwdriver",
        badge: "PDF",
        inputTypes: [.pdf],
        inputLabel: "PDF 檔案",
        actionTitle: "修復 PDF",
        keywords: ["repair", "fix", "recover", "corrupt", "broken", "修復", "損壞", "打不開", "救援", "xref"],
        quickActions: [
            "pdf.repair-pdf": { PTRepairSession.job() },
        ],
        makeSession: { PTRepairSession() }
    )
}

enum PTRepair {
    /// 檔案結尾的交叉參照（startxref）是否指向有效的位置。損壞的 PDF 常常在這裡出問題，
    /// 閱讀器要掃描整個檔案重建，慢而且不一定成功。
    static func structureIsValid(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 20 else { return false }
        let tail = min(size, 2048)
        try? handle.seek(toOffset: size - tail)
        guard let data = try? handle.read(upToCount: Int(tail)) else { return false }
        let text = String(decoding: data, as: UTF8.self)
        guard text.contains("%%EOF"), let range = text.range(of: "startxref", options: .backwards) else { return false }
        let digits = text[range.upperBound...].drop { $0.isWhitespace }.prefix { $0.isNumber }
        guard let offset = UInt64(digits), offset < size else { return false }
        try? handle.seek(toOffset: offset)
        guard let head = try? handle.read(upToCount: 24) else { return false }
        let start = String(decoding: head, as: UTF8.self)
        // 傳統的交叉參照表以 "xref" 開頭；交叉參照串流是一個 "N G obj"
        return start.hasPrefix("xref") || start.range(of: #"^\d+\s+\d+\s+obj"#, options: .regularExpression) != nil
    }
}

extension PTRepair {
    /// 結尾（交叉參照表與 trailer）遺失或損壞時：掃描整個檔案找出每個物件的位置與文件目錄，在後面接上新的交叉參照表。
    /// 只適用於一般的交叉參照表（物件沒有包在物件串流裡）。找不到文件目錄就回傳 nil。
    static func rebuildingTrailer(_ data: Data) -> Data? {
        // Latin-1 一個位元組對一個字元，字串位置就等於檔案位移
        guard data.count > 8, data.count < 200_000_000, let text = String(data: data, encoding: .isoLatin1),
              let regex = try? NSRegularExpression(pattern: #"(?<![0-9])(\d{1,7})\s+(\d{1,5})\s+obj\b"#) else { return nil }
        // 物件包在物件串流裡（PDF 1.5 起常見）或檔案有加密時，只找「N G obj」重建出來的檔案會缺頁或內容是亂碼，
        // 卻能被打開而看起來修好了；這兩種寧可回報無法修復
        if text.contains("/ObjStm") || text.range(of: #"/Filter\s*/Standard\b"#, options: .regularExpression) != nil || text.contains("/Encrypt") { return nil }
        let ns = text as NSString
        var offsets: [Int: (offset: Int, generation: Int)] = [:]
        var root: Int?
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        // 惡意檔案可以塞滿「1 0 obj 」這種短序列，產生上億個比對結果
        guard matches.count <= 2_000_000 else { return nil }
        for (i, m) in matches.enumerated() {
            guard let number = Int(ns.substring(with: m.range(at: 1))), let generation = Int(ns.substring(with: m.range(at: 2))), number > 0 else { continue }
            offsets[number] = (m.range.location, generation)   // 同一個編號出現多次（增量更新）時，以後面的為準
            let end = i + 1 < matches.count ? matches[i + 1].range.location : ns.length
            let body = ns.substring(with: NSRange(location: m.range.upperLocation, length: max(0, end - m.range.upperLocation)))
            if body.range(of: #"/Type\s*/Catalog\b"#, options: .regularExpression) != nil { root = number }
        }
        guard let root, let maxNumber = offsets.keys.max() else { return nil }
        // 物件編號遠大於實際物件數（一個 9999999 號物件就會讓交叉參照表膨脹到 200 MB）：不是正常的檔案
        guard maxNumber <= matches.count * 2 + 1000 else { return nil }
        var out = data
        if out.last != 0x0A { out.append(0x0A) }
        let xrefStart = out.count
        var table = "xref\n0 \(maxNumber + 1)\n0000000000 65535 f \n"
        for n in 1...maxNumber {
            if let e = offsets[n] { table += String(format: "%010ld %05ld n \n", e.offset, e.generation) } else { table += "0000000000 65535 f \n" }
        }
        table += "trailer\n<< /Size \(maxNumber + 1) /Root \(root) 0 R >>\nstartxref\n\(xrefStart)\n%%EOF\n"
        out.append(Data(table.utf8))
        return out
    }
}

private extension NSRange {
    var upperLocation: Int { location + length }
}

final class PTRepairSession: PTSession {
    override func optionsView() -> AnyView { AnyView(PTRepairOptions()) }

    override func makeJob() -> ToolJob { Self.job() }

    nonisolated static func job() -> ToolJob {
        .perFile { file, context in
            let wasValid = PTRepair.structureIsValid(file)
            var rebuilt = false
            var opened = PDFDocument(url: file)
            if opened == nil, let fixed = PTRepair.rebuildingTrailer(try Data(contentsOf: file, options: .mappedIfSafe)) {
                // 連 PDFKit 都打不開（結尾遺失）：自己重建交叉參照表，再試一次
                let scratch = try context.makeWorkDirectory().appendingPathComponent("rebuilt-input.pdf")
                try fixed.write(to: scratch)
                opened = PDFDocument(url: scratch)
                rebuilt = opened != nil
            }
            guard let doc = opened else {
                throw ConversionError.unreadable("「\(file.lastPathComponent)」損壞得太嚴重，讀不出頁面清單，無法修復。")
            }
            if doc.isLocked && !doc.unlock(withPassword: "") { throw ConversionError.passwordProtected }
            try PTPDF.refuseRestricted(doc, file)
            guard doc.pageCount > 0 else { throw ConversionError.emptyContent("讀不到任何頁面，無法修復。") }
            var entries: [PTPageEntry] = []
            var lost: [Int] = []
            for i in 0..<doc.pageCount {
                try context.checkCancellation()
                if doc.page(at: i)?.pageRef != nil { entries.append(PTPageEntry(doc: doc, index: i)) } else { lost.append(i + 1) }
            }
            guard !entries.isEmpty else { throw ConversionError.emptyContent("讀得到頁面清單，但每一頁的內容都壞了，無法修復。") }
            context.progress(0.2, "重新寫出 \(entries.count) 頁…")
            let tmp = try context.makeWorkDirectory().appendingPathComponent("repaired.pdf")
            try PTAssemble.write(entries, outline: PTOutline.nodes(from: doc, map: { $0 }), info: PTPDF.info(of: doc), to: tmp, context: context, span: 0.2...0.95)
            guard PTRepair.structureIsValid(tmp), let check = PDFDocument(url: tmp), check.pageCount == entries.count else {
                throw ConversionError.writeFailed("修復後的檔案驗證沒有通過，沒有儲存。")
            }
            var message = wasValid && !rebuilt ? "原檔結構看起來是正常的，已重新整理為 \(entries.count) 頁" : "已重建檔案結構，救回 \(entries.count) 頁"
            if !lost.isEmpty { message += "；第 \(lost.prefix(8).map(String.init).joined(separator: "、"))\(lost.count > 8 ? " 等" : "") 頁的內容壞了，沒有救回" }
            context.progress(1, message)
            return [try context.deliver(tmp, as: context.outputName(for: file, tag: "已修復", ext: "pdf"), for: file)]
        }
    }
}

private struct PTRepairOptions: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            OptionNote(text: "會把讀得出來的頁面、文字、字型與書籤重新寫成結構完整的新檔案，原檔不會被改動。內容本身壞掉的頁面救不回來，完成時會告訴你是哪幾頁。", systemImage: "info.circle")
            OptionNote(text: "這不是萬能的：如果檔案被截斷到只剩一半，只能救回讀得到的部分。", systemImage: "exclamationmark.triangle")
        }
    }
}
