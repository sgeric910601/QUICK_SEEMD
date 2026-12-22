import CoreGraphics
import CoreText
import Foundation
import PDFKit

// MARK: - 編輯內容

/// 對 PDF 的一筆修改。座標都是頁面座標（PDF 使用者空間，左下為原點）。
struct PTTextEdit: Identifiable, Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        /// 修改原有文字：刪掉這些字，在原位置寫上新文字
        case replace(keys: Set<PTGlyphKey>, original: String)
        /// 新增文字
        case add
        /// 塗白：刪掉範圍內的文字，再蓋上白色
        case whiteout
    }

    var id = UUID()
    var page: Int
    var kind: Kind
    /// replace：原文字範圍；whiteout：塗白範圍；add：依文字計算
    var rect: CGRect
    var text = ""
    /// 文字基線起點
    var origin: CGPoint = .zero
    var fontSize: CGFloat = 12
    var color = PTColor.black
    var bold = false
    var italic = false
    var serif = false
    /// 原文字的字型名稱（系統有安裝時沿用）
    var fontName: String?
    /// 頁面的旋轉角度（/Rotate）：新文字要轉回畫面上的水平方向
    var rotation = 0

    var isReplace: Bool { if case .replace = kind { return true } else { return false } }

    /// 畫面上這筆修改佔的範圍（點選用）。
    var frame: CGRect {
        switch kind {
        case .whiteout: return rect
        case .replace: return text.isEmpty ? rect : rect.union(PTEditRenderer.textFrame(self))
        case .add: return PTEditRenderer.textFrame(self)
        }
    }
}

// MARK: - 繪製（預覽與存檔共用，確保看到的就是存出來的）

enum PTEditRenderer {
    static func font(for edit: PTTextEdit) -> CTFont {
        let size = max(edit.fontSize, 1)
        if let name = edit.fontName, !name.hasPrefix("."), let installed = installedFont(name, size: size) { return installed }
        let cjk = edit.text.unicodeScalars.contains { (0x2E80...0x9FFF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) }
        let name: String
        switch (cjk, edit.serif, edit.bold) {
        case (true, false, false): name = "PingFangTC-Regular"
        case (true, false, true): name = "PingFangTC-Semibold"
        case (true, true, false): name = "STSongti-TC-Regular"
        case (true, true, true): name = "STSongti-TC-Bold"
        case (false, false, false): name = edit.italic ? "Helvetica-Oblique" : "Helvetica"
        case (false, false, true): name = edit.italic ? "Helvetica-BoldOblique" : "Helvetica-Bold"
        case (false, true, false): name = edit.italic ? "TimesNewRomanPS-ItalicMT" : "TimesNewRomanPSMT"
        case (false, true, true): name = edit.italic ? "TimesNewRomanPS-BoldItalicMT" : "TimesNewRomanPS-BoldMT"
        }
        return CTFontCreateWithName(name as CFString, size, nil)
    }

    /// 系統有安裝同名字型才用；CoreText 找不到時會給替代字型，這裡要分辨出來。
    private static func installedFont(_ name: String, size: CGFloat) -> CTFont? {
        let candidates = [name, name.replacingOccurrences(of: ",", with: "-")]
        for candidate in candidates {
            let font = CTFontCreateWithName(candidate as CFString, size, nil)
            let ps = CTFontCopyPostScriptName(font) as String
            let family = CTFontCopyFamilyName(font) as String
            if ps.caseInsensitiveCompare(candidate) == .orderedSame || family.replacingOccurrences(of: " ", with: "").caseInsensitiveCompare(candidate) == .orderedSame {
                return font
            }
        }
        return nil
    }

    static func line(for edit: PTTextEdit) -> CTLine {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font(for: edit),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): edit.color.cgColor,
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: edit.text, attributes: attrs))
    }

    /// 文字在頁面上的方向：配合頁面旋轉，讓文字在畫面上是水平的。
    static func textTransform(_ edit: PTTextEdit) -> CGAffineTransform {
        CGAffineTransform(translationX: edit.origin.x, y: edit.origin.y).rotated(by: CGFloat(edit.rotation) * .pi / 180)
    }

    /// 新文字每個字的中心點（頁面座標）。驗證時用來算「修改範圍內應該有幾個新字」，不能用整串的字數：
    /// 新文字比原範圍長的話，範圍外的字也會被算成額度，讓一個舊字蒙混過關。
    static func glyphCenters(_ edit: PTTextEdit) -> [CGPoint] {
        let line = line(for: edit)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        let transform = textTransform(edit)
        var out: [CGPoint] = []
        for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            CTRunGetAdvances(run, CFRange(location: 0, length: count), &advances)
            for k in 0..<count {
                out.append(CGPoint(x: positions[k].x + advances[k].width / 2, y: (ascent - descent) / 2).applying(transform))
            }
        }
        return out
    }

    static func textFrame(_ edit: PTTextEdit) -> CGRect {
        let line = line(for: edit)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let local = CGRect(x: 0, y: -descent, width: max(width, edit.fontSize * 0.5), height: ascent + descent)
        return local.applying(textTransform(edit))
    }

    /// 在頁面座標的繪圖環境中畫出一筆修改。
    /// - Parameter coverOriginal: 預覽用：蓋住原文字（存檔時原文字已從內容中刪除，不需要蓋）
    static func draw(_ edit: PTTextEdit, in ctx: CGContext, coverOriginal: Bool) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        switch edit.kind {
        case .whiteout:
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(edit.rect)
            return
        case .replace:
            if coverOriginal {
                ctx.setFillColor(CGColor(gray: 1, alpha: 1))
                ctx.fill(edit.rect)
            }
        case .add:
            break
        }
        guard !edit.text.isEmpty else { return }
        ctx.concatenate(textTransform(edit))
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        CTLineDraw(line(for: edit), ctx)
    }
}

// MARK: - 刪除原文字（改寫內容串流）

enum PTTextEraser {
    /// 移除指定的字，其餘內容不變。被移除的字以 TJ 位移取代，同一行後面的字留在原位。
    /// 有替代文字（ActualText）的標記內容一併拿掉屬性；droppedProperties 是改寫後不再被引用的具名屬性
    /// （/Properties 資源裡的替代文字也要一起丟掉）。沒有要刪的字時回傳 nil。
    /// drop：整個拿掉的指令（塗白完全蓋住的圖片）；包住它們的替代文字（例如圖片的 Alt）也一併拿掉。
    static func erase(_ scan: PTPageScan, remove: Set<PTGlyphKey>, drop: Set<Int> = []) throws -> (content: Data, droppedProperties: Set<String>)? {
        guard !remove.isEmpty || !drop.isEmpty else { return nil }
        var byOp: [Int: [PTGlyph]] = [:]
        for g in scan.glyphs { byOp[g.op, default: []].append(g) }
        let affected = Set(remove.map(\.op))
        let touched = affected.union(drop)
        let stripBDC = Set(scan.markedSpans.filter { span in touched.contains { span.ops.contains($0) } }.map(\.bdc))

        var stripped = Set<String>()
        var stillUsed = Set<String>()
        for (i, op) in scan.operations.enumerated() where op.op == "BDC" || op.op == "DP" {
            if let name = op.operands.last?.name { if stripBDC.contains(i) { stripped.insert(name) } else { stillUsed.insert(name) } }
        }

        let source = [UInt8](scan.content)
        var out = Data()
        for (i, op) in scan.operations.enumerated() {
            if drop.contains(i) { continue }
            if affected.contains(i) {
                let glyphs = (byOp[i] ?? []).sorted { $0.index < $1.index }
                out.append(Data(try rewrite(op, glyphs: glyphs, remove: remove).utf8))
            } else if stripBDC.contains(i), let tag = op.operands.first?.name {
                out.append(Data("\(PTContentWriter.name(tag)) BMC".utf8))
            } else {
                guard op.range.lowerBound >= 0, op.range.upperBound <= source.count else { throw PTContentError.malformed("range") }
                out.append(contentsOf: source[op.range])
            }
            out.append(0x0A)
        }
        return (out, stripped.subtracting(stillUsed))
    }

    private static func rewrite(_ op: PTContentOperation, glyphs: [PTGlyph], remove: Set<PTGlyphKey>) throws -> String {
        let elements: [PTOperand]
        switch op.op {
        case "TJ": elements = op.operands.last?.array ?? []
        case "Tj", "'", "\"": elements = Array(op.operands.suffix(1))
        default: throw PTContentError.malformed("not a text operator")
        }
        guard let font = glyphs.first?.font else { throw PTContentError.malformed("no glyphs") }
        var parts: [String] = []
        var number: Double = 0
        var kept = Data()
        var gi = 0
        func flushString() {
            if !kept.isEmpty { parts.append(PTContentWriter.hex(kept)); kept = Data() }
        }
        for element in elements {
            if let n = element.number {
                flushString()
                number += n
                continue
            }
            guard let s = element.string else { continue }
            for (code, length) in font.codes(in: s) {
                guard gi < glyphs.count, glyphs[gi].code == code else { throw PTContentError.malformed("glyph mismatch") }
                let g = glyphs[gi]
                gi += 1
                if remove.contains(PTGlyphKey(op: g.op, index: g.index)) {
                    flushString()
                    number -= g.advance
                } else {
                    if number != 0 { parts.append(PTContentWriter.number(number)); number = 0 }
                    for k in stride(from: length - 1, through: 0, by: -1) { kept.append(UInt8((code >> (8 * k)) & 0xFF)) }
                }
            }
        }
        guard gi == glyphs.count else { throw PTContentError.malformed("glyph count") }
        flushString()
        if number != 0 { parts.append(PTContentWriter.number(number)) }
        let tj = "[\(parts.joined(separator: " "))] TJ"
        switch op.op {
        case "'":
            return "T* " + tj
        case "\"":
            let aw = op.operands.count == 3 ? op.operands[0].number ?? 0 : 0
            let ac = op.operands.count == 3 ? op.operands[1].number ?? 0 : 0
            return "\(PTContentWriter.number(aw)) Tw \(PTContentWriter.number(ac)) Tc T* " + tj
        default:
            return tj
        }
    }
}

// MARK: - 套用並寫出

enum PTEditor {
    /// 依修改產生新的 PDF。原文字會從內容中真正刪除；做不到時直接失敗，不會只蓋白色了事。
    static func apply(_ edits: [PTTextEdit], to input: URL, output: URL, progress: @escaping (Double) -> Void = { _ in }) throws {
        let doc = try PTPDF.open(input)
        guard let cg = doc.documentRef else { throw ConversionError.unreadable(input.lastPathComponent) }
        let count = doc.pageCount
        let byPage = Dictionary(grouping: edits, by: \.page)
        if let bad = byPage.keys.first(where: { $0 < 0 || $0 >= count }) {
            throw ConversionError.other("第 \(bad + 1) 頁不存在。")
        }

        // 1. 每頁：刪原文字、畫新內容
        var contents: [Int: Data] = [:]
        var dropped: [Int: Set<String>] = [:]
        var dropXObjects: [Int: Set<String>] = [:]
        var droppedOps: [Int: Set<Int>] = [:]
        var removedTexts: [Int: [String]] = [:]
        var editedRegions: [Int: [CGRect]] = [:]
        let layerURL = output.deletingLastPathComponent().appendingPathComponent("edit-layer-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: layerURL) }
        guard let layerContext = CGContext(layerURL as CFURL, mediaBox: nil, [kCGPDFContextCreator: "QUICK_SEEMD"] as CFDictionary) else {
            throw ConversionError.writeFailed("無法建立 PDF。")
        }
        for i in 0..<count {
            guard let page = cg.page(at: i + 1) else { throw ConversionError.other("無法讀取第 \(i + 1) 頁。") }
            var media = page.getBoxRect(.mediaBox)
            layerContext.beginPage(mediaBox: &media)
            if let pageEdits = byPage[i] {
                let scan: PTPageScan
                do { scan = try PTTextScanner.scan(page) } catch {
                    throw ConversionError.other("第 \(i + 1) 頁的內容格式無法解析，無法安全地修改。")
                }
                // 標記內容（BDC／EMC）不成對時，替代文字的範圍算不準，改這一頁可能讓舊字殘留在屬性裡
                if !scan.markedBalanced, pageEdits.contains(where: { if case .add = $0.kind { return false } else { return true } }) {
                    throw ConversionError.other("第 \(i + 1) 頁的標記內容不成對，無法確定舊文字不會殘留，沒有儲存。")
                }
                var remove = Set<PTGlyphKey>()
                var dropImages = Set<Int>()
                var touchedImages = Set<Int>()
                for edit in pageEdits {
                    let region: CGRect
                    switch edit.kind {
                    case .replace(let keys, let original):
                        remove.formUnion(keys)
                        region = edit.rect
                        if !original.isEmpty { removedTexts[i, default: []].append(original) }
                    case .whiteout:
                        region = edit.rect
                        let covered = (doc.page(at: i)?.selection(for: region)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !covered.isEmpty { removedTexts[i, default: []].append(covered) }
                    case .add:
                        continue
                    }
                    editedRegions[i, default: []].append(region)
                    // 修改：範圍內的字（含重疊的陰影、假粗體、不可見的文字層）一併刪除
                    // 塗白：只要和範圍有重疊就刪除，避免邊緣的字被蓋住一半卻還留在檔案裡
                    for g in scan.glyphs {
                        let hit: Bool
                        if case .whiteout = edit.kind {
                            let overlap = g.box.intersection(region)
                            hit = !overlap.isNull && overlap.width > 0.2 && overlap.height > 0.2
                        } else {
                            hit = region.insetBy(dx: -0.5, dy: -0.5).contains(CGPoint(x: g.box.midX, y: g.box.midY))
                        }
                        if hit { remove.insert(PTGlyphKey(op: g.op, index: g.index)) }
                    }
                    // 塗白範圍裡的圖片：完全蓋住的整張刪除（指令與資源都拿掉），只蓋到一部分的稍後拒絕存檔
                    if case .whiteout = edit.kind {
                        for image in scan.images {
                            if region.insetBy(dx: -1, dy: -1).contains(image.bounds) { dropImages.insert(image.op) }
                            else if image.bounds.intersects(region.insetBy(dx: 1, dy: 1)) { touchedImages.insert(image.op) }
                        }
                    }
                    if let blocked = scan.opaque.first(where: { $0.bounds.intersects(region.insetBy(dx: 1, dy: 1)) }) {
                        throw ConversionError.other("第 \(i + 1) 頁有文字無法刪除（\(blocked.reason)），為了避免舊文字殘留，沒有儲存。")
                    }
                    // 註解與表單欄位畫在頁面內容之上、文字另外存放，無法只刪範圍內的部分
                    if let annotation = doc.page(at: i)?.annotations.first(where: { $0.type != "Link" && $0.bounds.intersects(region) }) {
                        let kind = annotation.type == "Widget" ? "表單欄位" : "註解"
                        throw ConversionError.other("第 \(i + 1) 頁的修改範圍裡有\(kind)，請先在其他程式移除後再編輯，以免原內容殘留。")
                    }
                }
                // 圖片無法只刪一部分（要重新編碼）；被蓋住的部分會原封不動留在白框底下
                guard touchedImages.isSubset(of: dropImages) else {
                    throw ConversionError.other("第 \(i + 1) 頁的塗白範圍只蓋到圖片的一部分。圖片無法只刪一部分，為了避免被蓋住的內容殘留，沒有儲存；請把塗白範圍拉大到蓋住整張圖片。")
                }
                let stillDrawn = Set(scan.operations.enumerated().compactMap { k, op in op.op == "Do" && !dropImages.contains(k) ? op.operands.last?.name : nil })
                dropXObjects[i] = Set(scan.images.filter { dropImages.contains($0.op) }.compactMap(\.name)).subtracting(stillDrawn)
                if !dropImages.isEmpty { droppedOps[i] = dropImages }
                let known = Set(scan.glyphs.map { PTGlyphKey(op: $0.op, index: $0.index) })
                guard remove.isSubset(of: known) else {
                    throw ConversionError.other("第 \(i + 1) 頁的內容和開啟時不同，請重新開啟檔案再編輯。")
                }
                do {
                    if let erased = try PTTextEraser.erase(scan, remove: remove, drop: dropImages) {
                        contents[i] = erased.content
                        dropped[i] = erased.droppedProperties
                    }
                } catch {
                    throw ConversionError.other("第 \(i + 1) 頁的文字無法安全刪除，沒有儲存。")
                }
                for edit in pageEdits { PTEditRenderer.draw(edit, in: layerContext, coverOriginal: false) }
            }
            layerContext.endPage()
            progress(0.6 * Double(i + 1) / Double(count))
        }
        layerContext.closePDF()
        guard let layer = CGPDFDocument(layerURL as CFURL), layer.numberOfPages == count else {
            throw ConversionError.writeFailed("無法建立新增的內容。")
        }

        // 1b. 刪掉的圖片可能還列在別頁共用的資源字典裡（沒有畫，但會被複製進新檔）。
        // 被刪的指令畫到的物件（含表單裡巢狀的）扣掉整份文件其他地方還在畫的，就是要從新檔排除的
        var excluded = Set<UnsafeRawPointer>()
        if !droppedOps.isEmpty {
            var removedReach = Set<UnsafeRawPointer>(), stillDrawn = Set<UnsafeRawPointer>()
            for p in 0..<count {
                guard let page = cg.page(at: p + 1) else { continue }
                let kept = PTTextScanner.drawnStreams(page, skipping: droppedOps[p] ?? [])
                guard kept.complete else {
                    throw ConversionError.other("第 \(p + 1) 頁的內容無法完整解析，無法確認刪除的圖片沒有被其他地方共用，沒有儲存。")
                }
                stillDrawn.formUnion(kept.streams)
                if let ops = droppedOps[p] {
                    let removed = PTTextScanner.drawnStreams(page, only: ops)
                    guard removed.complete else { throw ConversionError.other("第 \(p + 1) 頁要刪除的圖片內容無法解析，沒有儲存。") }
                    removedReach.formUnion(removed.streams)
                }
            }
            excluded = removedReach.subtracting(stillDrawn)
        }

        // 2. 物件層級複製頁面；有修改的頁面換上新內容，新文字直接併進頁面內容（之後仍可再編輯）。不提供 Quartz 重畫的備援：那會把舊文字畫回去。
        let writer = PTPDFWriter()
        writer.retain(doc)
        writer.retain(layer)
        writer.isCancelled = { Task.isCancelled }
        writer.excludedStreams = excluded
        writer.progress = { progress(0.6 + 0.3 * $0) }
        for i in 0..<count {
            guard let source = cg.page(at: i + 1) else { continue }
            writer.addPage(source, contents: contents[i], append: byPage[i] != nil ? layer.page(at: i + 1) : nil,
                           dropProperties: dropped[i] ?? [], dropXObjects: dropXObjects[i] ?? [], dropLinksIn: editedRegions[i] ?? [])
        }
        // 書籤與文件資訊裡也可能有被刪掉的文字：修改的原文換成新文字；仍含有被刪文字的書籤拿掉（子書籤往上提）、資訊欄位清除
        let renames = edits.compactMap { e -> (String, String)? in
            if case .replace(_, let original) = e.kind, original.count >= 2 { return (original, e.text) } else { return nil }
        }
        let removedNeedles = Set(removedTexts.values.flatMap { $0 }.map(normalized).filter { $0.count >= 2 })
        func scrub(_ text: String) -> String? {
            var t = text
            for (original, replacement) in renames { t = t.replacingOccurrences(of: original, with: replacement) }
            let n = normalized(t)
            let replaced = Set(renames.map { normalized($0.1) })
            // 被刪的字如果本來就出現在新文字裡（例如 12 改成 1212），不算殘留
            return removedNeedles.contains { needle in n.contains(needle) && !replaced.contains { $0.contains(needle) } } ? nil : t
        }
        func scrubbed(_ nodes: [PTOutlineNode]) -> [PTOutlineNode] {
            nodes.flatMap { node -> [PTOutlineNode] in
                var copy = node
                copy.children = scrubbed(node.children)
                guard let title = scrub(node.title) else { return copy.children }
                copy.title = title
                return [copy]
            }
        }
        writer.outline = scrubbed(PTOutline.nodes(from: doc, map: { $0 }))
        writer.info = PTPDF.info(of: doc).compactMapValues(scrub)
        writer.catalogSource = cg
        // 標記結構（StructTreeRoot）的替代文字可能含有被刪掉的原文：有刪字時不沿用（文件會失去無障礙標記）
        writer.catalogKeys = contents.isEmpty ? PTPDFWriter.wholeDocumentKeys
            : PTPDFWriter.wholeDocumentKeys.filter { $0 != "StructTreeRoot" && $0 != "MarkInfo" }
        do {
            try writer.write(to: output)
        } catch let error as ConversionError {
            try? FileManager.default.removeItem(at: output)
            throw error
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw ConversionError.other("這份 PDF 的結構無法安全地修改。")
        }

        // 3. 驗證：頁數相同、被改掉的文字確實少了
        guard let result = PDFDocument(url: output), result.pageCount == count else {
            try? FileManager.default.removeItem(at: output)
            throw ConversionError.writeFailed("寫出的 PDF 無法開啟。")
        }
        do {
            try verify(result: result, original: doc, byPage: byPage, removedTexts: removedTexts)
            // 刪掉的圖片：新檔裡任何資源都不能再找到同樣的圖片資料（不管有沒有畫出來）
            if !excluded.isEmpty, let resultRef = result.documentRef {
                let removedData = Set(PTTextScanner.reachableImages(cg).filter { excluded.contains($0.key) }.values)
                if PTTextScanner.reachableImages(resultRef).values.contains(where: { removedData.contains($0) }) {
                    throw ConversionError.other("刪除的圖片資料仍在檔案裡，為了安全沒有儲存。")
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
        progress(1)
    }

    /// 存檔後的驗證：被改掉的文字確實少了。失敗時 throw，由呼叫端負責刪掉輸出檔。
    static func verify(result: PDFDocument, original doc: PDFDocument, byPage: [Int: [PTTextEdit]], removedTexts: [Int: [String]]) throws {
        // 塗白與修改範圍內，除了新寫上的字之外不能再有任何字
        for (i, pageEdits) in byPage {
            guard let page = result.documentRef?.page(at: i + 1), let scan = try? PTTextScanner.scan(page) else {
                throw ConversionError.writeFailed("寫出的 PDF 無法檢查。")
            }
            let written = pageEdits.filter { !$0.text.isEmpty && $0.kind != .whiteout }
            let writtenFrames = written.map { (frame: PTEditRenderer.textFrame($0), glyphs: CTLineGetGlyphCount(PTEditRenderer.line(for: $0))) }
            for edit in pageEdits {
                var leftover: Bool
                switch edit.kind {
                case .whiteout:
                    leftover = scan.glyphs.contains { g in
                        let overlap = g.box.intersection(edit.rect)
                        guard !overlap.isNull, overlap.width > 0.2, overlap.height > 0.2 else { return false }
                        return !writtenFrames.contains { $0.frame.insetBy(dx: -1, dy: -1).contains(CGPoint(x: g.box.midX, y: g.box.midY)) }
                    }
                    // 圖片也不能留在白框底下（完全蓋住的應已刪除，蓋到一部分的不會存檔）
                    if scan.images.contains(where: { $0.bounds.intersects(edit.rect.insetBy(dx: 1, dy: 1)) }) { leftover = true }
                    // 掃描器看不到的字也不能留：用 PDFKit 獨立讀一次塗白範圍，除了新寫上的字之外要是空的
                    if !leftover, let pdfPage = result.page(at: i) {
                        // 只有寫在這個範圍上的新字可以出現；整頁的新字都算的話，別處的新字會讓殘留的舊字過關
                        let allowedChars = Set(zip(written, writtenFrames).filter { $0.1.frame.intersects(edit.rect) }
                            .flatMap { $0.0.text.filter { !$0.isWhitespace } })
                        let read = normalized(pdfPage.selection(for: edit.rect.insetBy(dx: 1, dy: 1))?.string ?? "")
                        if read.contains(where: { !allowedChars.contains($0) }) { leftover = true }
                    }
                case .replace:
                    // 原範圍內的字數不能多於新文字的字數，而且剩下的每個字都必須是新寫上的字（不只比數量）
                    let inside = scan.glyphs.filter { edit.rect.insetBy(dx: -0.5, dy: -0.5).contains(CGPoint(x: $0.box.midX, y: $0.box.midY)) }
                    // 額度是「中心點落在範圍內的新字」個數（多留 1pt，邊界上的新字不會被誤判成舊字）
                    let allowed = written.reduce(0) { sum, w in
                        sum + PTEditRenderer.glyphCenters(w).filter { edit.rect.insetBy(dx: -1, dy: -1).contains($0) }.count
                    }
                    leftover = inside.count > allowed
                    if !leftover, let pdfPage = result.page(at: i) {
                        // 剩下的每個字都必須是新寫上的字：用 PDFKit 自己的解碼讀出每個字的內容，不屬於新文字就是舊字殘留
                        var expected = Set<Character>()
                        for (w, frame) in zip(written, writtenFrames) where frame.frame.intersects(edit.rect) {
                            for ch in w.text where !ch.isWhitespace { expected.insert(ch) }
                        }
                        for g in inside {
                            let core = g.box.insetBy(dx: g.box.width * 0.3, dy: g.box.height * 0.3)
                            let read = normalized(pdfPage.selection(for: core)?.string ?? "")
                            // 讀不到內容的位置交給上面的字數檢查
                            if read.contains(where: { !expected.contains($0) }) { leftover = true; break }
                        }
                    }
                case .add:
                    leftover = false
                }
                if leftover {
                    throw ConversionError.other("第 \(i + 1) 頁的原文字沒有完全刪除，為了安全沒有儲存。")
                }
            }
        }
        for (i, originals) in removedTexts {
            let before = normalized(doc.page(at: i)?.string ?? "")
            let after = normalized(result.page(at: i)?.string ?? "")
            for original in Set(originals) {
                let needle = normalized(original)
                guard !needle.isEmpty else { continue }
                let removed = originals.filter { normalized($0) == needle }.count
                let added = (byPage[i] ?? []).reduce(0) { $0 + occurrences(needle, in: normalized($1.text)) }
                if occurrences(needle, in: after) > max(0, occurrences(needle, in: before) - removed) + added {
                    throw ConversionError.other("第 \(i + 1) 頁的原文字沒有完全刪除，為了安全沒有儲存。")
                }
            }
        }
    }

    static func normalized(_ s: String) -> String { s.filter { !$0.isWhitespace } }

    static func occurrences(_ needle: String, in hay: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var range = hay.startIndex..<hay.endIndex
        while let found = hay.range(of: needle, range: range) {
            count += 1
            range = found.upperBound..<hay.endIndex
        }
        return count
    }
}