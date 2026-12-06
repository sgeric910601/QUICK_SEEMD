import AppKit
import CoreText
import Foundation
import PDFKit

// 「PDF 轉 Word／Excel 的表格」自我檢查：產生有框線、有合併儲存格、無框線的測試 PDF（全部是虛構資料），
// 轉成 Word 後拆開 docx 檢查表格的列、欄、合併與文字；另外檢查文字擷取的排版與 HTML 的編碼判斷。
// 編譯方式見 README「開發測試」。

setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ ok: Bool, _ message: String) {
    print(ok ? "  ✓ \(message)" : "  ✗ \(message)")
    if !ok { failures += 1 }
}

let work = ProcessInfo.processInfo.environment["KEEP_DIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory.appendingPathComponent("pdf-table-check-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
defer { if ProcessInfo.processInfo.environment["KEEP_DIR"] == nil { try? FileManager.default.removeItem(at: work) } }

// MARK: 測試檔

/// 表格的一個格子：文字、列起訖、欄起訖（含頭尾）。
struct Cell { var text: String; var r0: Int; var r1: Int; var c0: Int; var c1: Int }

enum Border { case none, stroke, fill }

/// 畫一頁：標題、表格、表格後的段落。border = .none 時不畫框線（靠文字對齊）；.fill 用細長的填色矩形畫框線（瀏覽器的做法）。
/// 框線只畫在「不被合併吃掉」的格邊上，所以合併儲存格內部沒有線。pad 是文字離格子左邊的距離。
func makeTablePDF(_ url: URL, title: String, cells: [Cell], colX: [CGFloat], rowY: [CGFloat], border: Border, after: String, pad: CGFloat = 8, size: CGFloat = 12,
                  extra: (CGContext) -> Void = { _ in }) {
    var media = CGRect(x: 0, y: 0, width: 595, height: 842)
    let ctx = CGContext(url as CFURL, mediaBox: &media, nil)!
    ctx.beginPage(mediaBox: &media)
    func text(_ s: String, _ x: CGFloat, _ y: CGFloat, size: CGFloat = 12) {
        let cjk = s.unicodeScalars.contains { $0.value > 0x2E80 }
        let f = CTFontCreateWithName((cjk ? "PingFangTC-Regular" : "Helvetica") as CFString, size, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.init(kCTFontAttributeName as String): f]))
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, ctx)
    }
    text(title, 72, 790, size: 18)
    // 每個格子畫四條邊；相鄰格子重疊的邊畫兩次沒關係，合併格內部不會有邊
    for c in cells where border != .none {
        let rect = CGRect(x: colX[c.c0], y: rowY[c.r1 + 1], width: colX[c.c1 + 1] - colX[c.c0], height: rowY[c.r0] - rowY[c.r1 + 1])
        if border == .stroke {
            ctx.setStrokeColor(CGColor(gray: 0, alpha: 1))
            ctx.setLineWidth(1)
            ctx.stroke(rect)
        } else {
            ctx.setFillColor(CGColor(gray: 0, alpha: 1))
            let t: CGFloat = 1
            ctx.fill(CGRect(x: rect.minX - t / 2, y: rect.minY - t / 2, width: rect.width + t, height: t))
            ctx.fill(CGRect(x: rect.minX - t / 2, y: rect.maxY - t / 2, width: rect.width + t, height: t))
            ctx.fill(CGRect(x: rect.minX - t / 2, y: rect.minY - t / 2, width: t, height: rect.height + t))
            ctx.fill(CGRect(x: rect.maxX - t / 2, y: rect.minY - t / 2, width: t, height: rect.height + t))
        }
    }
    for c in cells where !c.text.isEmpty {
        text(c.text, colX[c.c0] + pad, rowY[c.r0] - 20, size: size)
    }
    text(after, 72, rowY.last! - 40)
    extra(ctx)
    ctx.endPage()
    ctx.closePDF()
}

/// 把 [[String]] 轉成一格一格的 Cell（沒有合併）。
func plainCells(_ rows: [[String]]) -> [Cell] {
    var out: [Cell] = []
    for (r, row) in rows.enumerated() { for (c, t) in row.enumerated() { out.append(Cell(text: t, r0: r, r1: r, c0: c, c1: c)) } }
    return out
}

// MARK: 拆 docx

struct DocxCell { var text = ""; var gridSpan = 1; var vMerge: String? }   // vMerge: nil 無、"restart"、"continue"
struct DocxTable { var rows: [[DocxCell]] = [] }

final class DocxReader: NSObject, XMLParserDelegate {
    var tables: [DocxTable] = []
    var paragraphsOutsideTables: [String] = []
    private var depth = 0
    private var cell: DocxCell?
    private var row: [DocxCell]?
    private var inText = false
    private var paragraphText = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        switch name {
        case "w:tbl": depth += 1; if depth == 1 { tables.append(DocxTable()) }
        case "w:tr": if depth == 1 { row = [] }
        case "w:tc": if depth == 1 { cell = DocxCell() }
        case "w:gridSpan": if cell != nil, let v = attributes["w:val"], let n = Int(v) { cell?.gridSpan = n }
        case "w:vMerge": if cell != nil { cell?.vMerge = attributes["w:val"] ?? "continue" }
        case "w:p": paragraphText = ""
        case "w:t": inText = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { if inText { paragraphText += string } }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "w:t": inText = false
        case "w:p":
            if var c = cell {
                if !c.text.isEmpty && !paragraphText.isEmpty { c.text += "\n" }
                c.text += paragraphText
                cell = c
            } else if depth == 0 { paragraphsOutsideTables.append(paragraphText) }
        case "w:tc": if depth == 1, let c = cell { row?.append(c); cell = nil }
        case "w:tr": if depth == 1, let r = row { tables[tables.count - 1].rows.append(r); row = nil }
        case "w:tbl": depth -= 1
        default: break
        }
    }
}

func readDocx(_ url: URL) -> DocxReader? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    p.arguments = ["-p", url.path, "word/document.xml"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let reader = DocxReader()
    let parser = XMLParser(data: data)
    parser.delegate = reader
    return parser.parse() ? reader : nil
}

func convert(_ pdf: URL) async throws -> DocxReader {
    if ProcessInfo.processInfo.environment["DEBUG_LINES"] != nil, let d = PDFDocument(url: pdf), let p = d.page(at: 0) {
        for l in OTPDFText.lines(on: p) { print("      行 x=\(Int(l.frame.minX))…\(Int(l.frame.maxX)) y=\(Int(l.frame.minY)) 「\(l.text)」") }
    }
    let outDir = work.appendingPathComponent("out-\(pdf.deletingPathExtension().lastPathComponent)")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let context = ToolContext(output: .folder(outDir), progress: { _, _ in })
    let docx = try await OTPDFConvert.toWordText(pdf, ocr: false, context: context)
    guard let reader = readDocx(docx) else { throw ConversionError.other("無法讀取輸出的 docx") }
    return reader
}

func describe(_ t: DocxTable) -> String {
    t.rows.map { row in row.map { c in
        (c.vMerge == "continue" ? "↑" : c.text.replacingOccurrences(of: "\n", with: "⏎")) + (c.gridSpan > 1 ? "×\(c.gridSpan)" : "") + (c.vMerge == "restart" ? "↓" : "")
    }.joined(separator: " | ") }.joined(separator: "\n      ")
}

/// 某一列各格的文字（vMerge 延續的格以 "↑" 表示）。
func rowTexts(_ row: [DocxCell]) -> [String] { row.map { $0.vMerge == "continue" ? "↑" : $0.text } }

// MARK: 1. 有框線、有合併儲存格（最常見的報表表頭）

print("1. 有框線＋合併儲存格（橫向合併、縱向合併）")
do {
    let colX: [CGFloat] = [72, 162, 252, 342, 432, 522]
    let rowY: [CGFloat] = [740, 710, 680, 650, 620]
    let cells = [
        Cell(text: "Region", r0: 0, r1: 1, c0: 0, c1: 0),
        Cell(text: "Sales", r0: 0, r1: 0, c0: 1, c1: 2),
        Cell(text: "Cost", r0: 0, r1: 0, c0: 3, c1: 4),
        Cell(text: "Q1", r0: 1, r1: 1, c0: 1, c1: 1), Cell(text: "Q2", r0: 1, r1: 1, c0: 2, c1: 2),
        Cell(text: "Q1", r0: 1, r1: 1, c0: 3, c1: 3), Cell(text: "Q2", r0: 1, r1: 1, c0: 4, c1: 4),
    ] + plainCells([["North", "120", "130", "80", "85"], ["South", "200", "210", "90", "95"]]).map { c -> Cell in
        var c = c; c.r0 += 2; c.r1 += 2; return c
    }
    let pdf = work.appendingPathComponent("merged.pdf")
    makeTablePDF(pdf, title: "Sales Summary", cells: cells, colX: colX, rowY: rowY, border: .stroke, after: "Figures are illustrative.")
    let doc = try await convert(pdf)
    check(doc.tables.count == 1, "只有一個表格（實際 \(doc.tables.count)）")
    if let t = doc.tables.first {
        print("      " + describe(t))
        check(t.rows.count == 4, "4 列（實際 \(t.rows.count)）")
        if t.rows.count == 4 {
            check(rowTexts(t.rows[0]) == ["Region", "Sales", "Cost"] && t.rows[0].map(\.gridSpan) == [1, 2, 2], "表頭列：Region｜Sales（跨 2 欄）｜Cost（跨 2 欄）")
            check(t.rows[0][0].vMerge == "restart", "Region 縱向合併的起點")
            check(rowTexts(t.rows[1]) == ["↑", "Q1", "Q2", "Q1", "Q2"], "第二列：縱向合併延續＋四個季度")
            check(rowTexts(t.rows[2]) == ["North", "120", "130", "80", "85"], "資料列 North 每格獨立")
            check(rowTexts(t.rows[3]) == ["South", "200", "210", "90", "95"], "資料列 South 每格獨立")
        }
    }
    check(doc.paragraphsOutsideTables.contains { $0.contains("Sales Summary") }, "標題在表格外")
    check(doc.paragraphsOutsideTables.contains { $0.contains("illustrative") }, "表格後的說明在表格外")

    // 1b. 表頭下面畫雙線（相距 2.5pt）：仍要以框線為準（合併儲存格還在），不能多出一列假格子或退回對齊模式
    let doubled = work.appendingPathComponent("merged-double-rule.pdf")
    makeTablePDF(doubled, title: "Sales Summary", cells: cells, colX: colX, rowY: rowY, border: .stroke, after: "Figures are illustrative.") { ctx in
        ctx.setLineWidth(1)
        ctx.stroke(CGRect(x: colX.first!, y: rowY[2] - 2.5, width: colX.last! - colX.first!, height: 0))
    }
    let d2 = try await convert(doubled)
    if let t = d2.tables.first, d2.tables.count == 1 {
        print("      " + describe(t))
        check(t.rows.count == 4 && t.rows[0].map(\.gridSpan) == [1, 2, 2] && t.rows[0][0].vMerge == "restart",
              "雙線框：4 列、表頭合併儲存格仍然認得（實際 \(t.rows.count) 列）")
    } else { check(false, "雙線框：只有一個表格（實際 \(d2.tables.count)）") }
}

// MARK: 2. 有框線、中文、沒有合併

print("2. 有框線、中文、沒有合併")
do {
    let colX: [CGFloat] = [72, 192, 312, 432]
    let rowY: [CGFloat] = [740, 710, 680, 650]
    let rows = [["部門", "專案", "狀態"], ["業務部", "網站改版", "進行中"], ["研發部", "資料遷移", "已完成"]]
    let pdf = work.appendingPathComponent("cjk.pdf")
    makeTablePDF(pdf, title: "專案進度（虛構）", cells: plainCells(rows), colX: colX, rowY: rowY, border: .stroke, after: "備註：僅供測試。")
    let doc = try await convert(pdf)
    check(doc.tables.count == 1, "只有一個表格（實際 \(doc.tables.count)）")
    if let t = doc.tables.first {
        print("      " + describe(t))
        check(t.rows.map(rowTexts) == rows, "3×3 每格文字正確")
        check(t.rows.allSatisfy { $0.allSatisfy { $0.gridSpan == 1 && $0.vMerge == nil } }, "沒有多餘的合併")
    }
}

// MARK: 3. 沒有框線，靠對齊（不能退步）

print("3. 沒有框線的對齊表格（維持原本能力）")
do {
    let colX: [CGFloat] = [72, 192, 312, 432]
    let rowY: [CGFloat] = [740, 710, 680, 650, 620]
    let rows = [["Item", "Price", "Stock"], ["Pen", "1.20", "300"], ["Ink", "8.50", "40"], ["Paper", "4.00", "120"]]
    let pdf = work.appendingPathComponent("borderless.pdf")
    makeTablePDF(pdf, title: "Price List", cells: plainCells(rows), colX: colX, rowY: rowY, border: .none, after: "Prices are illustrative.")
    let doc = try await convert(pdf)
    check(doc.tables.count == 1, "只有一個表格（實際 \(doc.tables.count)）")
    if let t = doc.tables.first {
        print("      " + describe(t))
        check(t.rows.map(rowTexts) == rows, "4×3 每格文字正確")
    }
}

// MARK: 4. 瀏覽器風格：細長填色矩形當框線、欄很窄、文字貼著邊框（原本使用者回報的情況）

print("4. 瀏覽器風格的表格（填色矩形框線、窄欄、合併儲存格）")
do {
    let colX: [CGFloat] = (0...5).map { 72 + CGFloat($0) * 62 }
    let rowY: [CGFloat] = [740, 712, 684, 656, 628]
    var cells = [
        Cell(text: "Region", r0: 0, r1: 1, c0: 0, c1: 0),
        Cell(text: "Sales", r0: 0, r1: 0, c0: 1, c1: 2),
        Cell(text: "Cost", r0: 0, r1: 0, c0: 3, c1: 4),
        Cell(text: "Q1", r0: 1, r1: 1, c0: 1, c1: 1), Cell(text: "Q2", r0: 1, r1: 1, c0: 2, c1: 2),
        Cell(text: "Q1", r0: 1, r1: 1, c0: 3, c1: 3), Cell(text: "Q2", r0: 1, r1: 1, c0: 4, c1: 4),
    ]
    for (r, row) in [["Northern", "1,200.50", "1,350.25", "880.00", "905.75"], ["Southern", "2,010.00", "2,100.40", "990.10", "995.00"]].enumerated() {
        for (c, t) in row.enumerated() { cells.append(Cell(text: t, r0: r + 2, r1: r + 2, c0: c, c1: c)) }
    }
    let pdf = work.appendingPathComponent("browser.pdf")
    makeTablePDF(pdf, title: "Browser Report", cells: cells, colX: colX, rowY: rowY, border: .fill, after: "Generated for testing.", pad: 3, size: 11)
    let doc = try await convert(pdf)
    check(doc.tables.count == 1, "只有一個表格（實際 \(doc.tables.count)）")
    if let t = doc.tables.first {
        print("      " + describe(t))
        check(t.rows.count == 4, "4 列（實際 \(t.rows.count)）")
        if t.rows.count == 4 {
            check(rowTexts(t.rows[0]) == ["Region", "Sales", "Cost"] && t.rows[0].map(\.gridSpan) == [1, 2, 2], "表頭列：Region｜Sales（跨 2 欄）｜Cost（跨 2 欄）")
            check(rowTexts(t.rows[1]) == ["↑", "Q1", "Q2", "Q1", "Q2"], "第二列：縱向合併延續＋四個季度")
            check(rowTexts(t.rows[2]) == ["Northern", "1,200.50", "1,350.25", "880.00", "905.75"], "資料列 Northern 每格獨立（沒有黏在一起）")
            check(rowTexts(t.rows[3]) == ["Southern", "2,010.00", "2,100.40", "990.10", "995.00"], "資料列 Southern 每格獨立")
        }
    }
}

// MARK: 5. Excel 的格子：框線表格用框線決定儲存格

print("5. 轉 Excel：框線表格的儲存格")
do {
    let doc = PDFDocument(url: work.appendingPathComponent("merged.pdf"))!
    let text = try OTPDFText.pageText(doc.page(at: 0)!, ocr: false)
    let grid = OTPDFConvert.tableGrid(text)
    print("      " + grid.map { $0.joined(separator: " | ") }.joined(separator: "\n      "))
    check(grid.contains(["Region", "Sales", "", "Cost", ""]), "表頭列：合併儲存格的文字放在左上角，其餘留空")
    check(grid.contains(["", "Q1", "Q2", "Q1", "Q2"]), "第二列：縱向合併的格子留空")
    check(grid.contains(["North", "120", "130", "80", "85"]) && grid.contains(["South", "200", "210", "90", "95"]), "資料列每格獨立")
    check(grid.first?.first == "Sales Summary", "表格上方的標題在最前面")
    check(grid.last?.first == "Figures are illustrative.", "表格下方的說明在最後面")
}

// MARK: 6. 不能把不是表格的東西當成表格

print("6. 防誤判：外框、底線、一般段落")
do {
    var media = CGRect(x: 0, y: 0, width: 595, height: 842)
    let url = work.appendingPathComponent("notatable.pdf")
    let ctx = CGContext(url as CFURL, mediaBox: &media, nil)!
    ctx.beginPage(mediaBox: &media)
    func text(_ s: String, _ x: CGFloat, _ y: CGFloat, size: CGFloat = 12) {
        let f = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.init(kCTFontAttributeName as String): f]))
        ctx.textMatrix = .identity; ctx.textPosition = CGPoint(x: x, y: y); CTLineDraw(line, ctx)
    }
    text("Meeting Notes", 72, 780, size: 18)
    ctx.setStrokeColor(CGColor(gray: 0, alpha: 1)); ctx.setLineWidth(1)
    ctx.move(to: CGPoint(x: 72, y: 770)); ctx.addLine(to: CGPoint(x: 520, y: 770)); ctx.strokePath()   // 標題底線
    ctx.stroke(CGRect(x: 72, y: 640, width: 448, height: 100))                                              // 一個框起來的段落
    text("The quick brown fox jumps over the lazy dog and keeps running", 80, 720)
    text("through the quiet fields until the sun finally sets behind the", 80, 700)
    text("distant hills, leaving only a soft glow on the horizon tonight.", 80, 680)
    ctx.endPage(); ctx.closePDF()
    let doc = try await convert(url)
    check(doc.tables.isEmpty, "外框加底線的段落不是表格（實際 \(doc.tables.count) 個）")
    check(doc.paragraphsOutsideTables.contains { $0.contains("quick brown fox") }, "段落文字還在")
    let page = try OTPDFText.pageText(PDFDocument(url: url)!.page(at: 0)!, ocr: false)
    check(OTPDFConvert.tableGrid(page).allSatisfy { $0.count == 1 }, "轉 Excel 時也不會被切成多欄")
}

// MARK: 7. 擷取表格（CSV）工具

print("7. 工具「擷取表格（CSV）」")
do {
    func runTool(_ name: String, combine: Bool = false, pages: String = "") async throws -> [String] {
        let dir = work.appendingPathComponent("csv-\(name)-\(combine)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ctx = ToolContext(output: .folder(dir), progress: { _, _ in })
        let outs = try await OTTablesSession.job(pages: pages, combine: combine).run([work.appendingPathComponent("\(name).pdf")], ctx)
        return try outs.map { url in
            let data = try Data(contentsOf: url)
            check(data.starts(with: [0xEF, 0xBB, 0xBF]), "\(url.lastPathComponent) 有 UTF-8 BOM（Excel 才不會亂碼）")
            return String(decoding: data.dropFirst(3), as: UTF8.self)
        }
    }
    let merged = try await runTool("merged")
    check(merged.count == 1, "一頁一張表格 → 一個檔案（實際 \(merged.count)）")
    check(merged.first == "Region,Sales,,Cost,\r\n,Q1,Q2,Q1,Q2\r\nNorth,120,130,80,85\r\nSouth,200,210,90,95\r\n", "合併儲存格：文字在左上角，其餘留空")
    let browser = try await runTool("browser")
    check(browser.first?.contains("Northern,\"1,200.50\",\"1,350.25\",880.00,905.75\r\n") == true, "含逗號的欄位用雙引號包起來")
    let cjk = try await runTool("cjk", combine: true)
    check(cjk.first == "部門,專案,狀態\r\n業務部,網站改版,進行中\r\n研發部,資料遷移,已完成\r\n", "中文內容正確")
    // 公式注入：= + - @ 開頭的文字不能被試算表當公式執行；純數字（含負數、千分位）不能被弄壞
    let cellsText = [["Name", "Value"], ["=SUM(A1:A2)", "-5"], ["@cmd", "+86"], ["-abc", "-1,200"], ["ok", "12%"]]
    makeTablePDF(work.appendingPathComponent("formula.pdf"), title: "Formula Test", cells: plainCells(cellsText),
                 colX: [72, 252, 432], rowY: [740, 710, 680, 650, 620, 590], border: .stroke, after: "end")
    let formula = try await runTool("formula")
    check(formula.first == "Name,Value\r\n'=SUM(A1:A2),-5\r\n'@cmd,+86\r\n'-abc,\"-1,200\"\r\nok,12%\r\n", "公式開頭的文字加單引號；數字（-5、+86、-1,200、12%）維持原樣")
    var failedWithMessage: String?
    do { _ = try await runTool("notatable") } catch { failedWithMessage = "\(error)" }
    check(failedWithMessage != nil, "沒有表格的 PDF 會明確回報找不到，不會產生空檔案")
    var badRange = false
    do { _ = try await runTool("merged", pages: "9") } catch { badRange = true }
    check(badRange, "超出範圍的頁碼會回報錯誤")
}

print("儲存格內的閱讀順序")
do {
    func line(_ t: String, _ x: CGFloat, _ y: CGFloat) -> OTTextLine {
        OTTextLine(frame: CGRect(x: x, y: y, width: 40, height: 10), runs: [OTTextRun(text: t, fontFamily: "Helvetica", size: 10, bold: false, italic: false, color: nil)])
    }
    // 同一行的兩段字，右邊那段的 minY 稍微小一點；第二行在下面
    let order = OTLayout.readingOrder([line("右", 60, 100), line("左", 10, 100.2), line("下一行", 10, 112)]).map(\.text)
    check(order == ["左", "右", "下一行"], "同一行由左而右、再換下一行（\(order.joined(separator: " ")))")
}

// MARK: 8. 文字擷取的排版

print("8. 文字擷取：邊緣字、段落、字距")
do {
    /// 一頁只有文字：每項是（文字, x, y, 字級）
    func textPDF(_ name: String, _ items: [(String, CGFloat, CGFloat, CGFloat)]) -> PDFPage {
        var media = CGRect(x: 0, y: 0, width: 595, height: 842)
        let url = work.appendingPathComponent("\(name).pdf")
        let ctx = CGContext(url as CFURL, mediaBox: &media, nil)!
        ctx.beginPage(mediaBox: &media)
        for (s, x, y, size) in items {
            let cjk = s.unicodeScalars.contains { $0.value > 0x2E80 }
            let f = CTFontCreateWithName((cjk ? "PingFangTC-Regular" : "Helvetica") as CFString, size, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.init(kCTFontAttributeName as String): f]))
            ctx.textMatrix = .identity; ctx.textPosition = CGPoint(x: x, y: y); CTLineDraw(line, ctx)
        }
        ctx.endPage(); ctx.closePDF()
        return PDFDocument(url: url)!.page(at: 0)!
    }
    func paragraphs(_ page: PDFPage) throws -> [String] {
        OTLayout.blocks(try OTPDFText.pageText(page, ocr: false)).compactMap { b in
            if case .paragraph(let p) = b { return p.runs.map(\.text).joined() } else { return nil }
        }
    }

    // 框線表格裡貼著鄰格的中文字不能掉（原本「數量」只剩「數」、「金額」只剩「額」）
    makeTablePDF(work.appendingPathComponent("edge.pdf"), title: "Edge", cells: plainCells([["品項名稱", "Qty 數量", "金額 Amount"], ["虛構商品甲", "12", "1,200.50"], ["Sample B 乙", "3", "45"]]),
                 colX: [72, 200, 330, 460], rowY: [760, 730, 700, 670], border: .stroke, after: "end", pad: 6, size: 11)
    let edge = OTPDFConvert.tableGrid(try OTPDFText.pageText(PDFDocument(url: work.appendingPathComponent("edge.pdf"))!.page(at: 0)!, ocr: false))
    check(edge.contains { $0.contains("Qty 數量") && $0.contains("金額 Amount") }, "框線表格的邊緣字完整（\(edge.first { $0.contains { $0.hasPrefix("Qty") } } ?? []))")

    // 換行的中文段落比頁面上最寬的行窄：仍要接成一段，不能每行一段
    let wrapped = ["這是一段虛構的中文內容用來測試換行", "後的段落是否能正確接回同一個段落", "而不會因為頁面下方有比較寬的行就", "每一行都被切成獨立的段落。"]
    var items = wrapped.enumerated().map { (i, t) in (t, CGFloat(72), CGFloat(760 - i * 16), CGFloat(11)) }
    items.append(("A much wider fictitious line further down the page that reaches far to the right edge.", 72, 680, 11))
    let paras = try paragraphs(textPDF("narrow", items))
    check(paras.first == wrapped.joined(), "較窄的中文段落接成一段（實際 \(paras.count) 段：\(paras.prefix(2))）")

    // 左右齊行的英文字距很寬：接成一般空白，不是 Tab
    let words = ["Justified", "line", "with", "wide", "gaps"]
    var x: CGFloat = 72
    let placed = words.map { w -> (String, CGFloat, CGFloat, CGFloat) in
        let f = CTFontCreateWithName("Helvetica" as CFString, 10, nil)
        let width = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(NSAttributedString(string: w, attributes: [.init(kCTFontAttributeName as String): f])), nil, nil, nil)
        defer { x += CGFloat(width) + 20 }   // 兩個字寬的空隙：超過切段門檻（1.5 個字寬），但仍是同一行的字距
        return (w, x, 760, 10)
    }
    let justified = try paragraphs(textPDF("justified", placed))
    check(justified.first == words.joined(separator: " "), "寬字距的英文接成空白（實際 \(justified.first.map { $0.debugDescription } ?? "nil")）")

    // PDFKit 在拉開字距的中文之間補的空白要拿掉；中英之間與英文之間的空白保留
    let spaced = CVPDFConverter.joinCJKSpacing("分 散 對齊 的 中文 and English 字 詞，Apple 蘋果 「引 號」")
    check(spaced == "分散對齊的中文 and English 字詞，Apple 蘋果「引號」", "中文字之間的多餘空白拿掉（實際 \(spaced)）")
}

// MARK: 9. HTML 沒寫 <meta charset>

print("9. 沒寫編碼的 UTF-8 HTML")
do {
    let html = work.appendingPathComponent("nometa.html")
    try Data("<!DOCTYPE html><html><head><title>t</title></head><body><h1>虛構標題</h1><p>中文內容 café</p></body></html>".utf8).write(to: html)
    let dir = work.appendingPathComponent("out-nometa")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let outs = try await ConversionEngine.convert(html, toFormatID: "txt", options: ConversionOptions(), outputDirectory: dir) { _ in }
    let text = outs.first.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    check(text.contains("虛構標題") && text.contains("中文內容 café"), "當成 UTF-8 讀，不是亂碼（實際 \(text.prefix(30).debugDescription)）")
}

print(failures == 0 ? "\n全部通過" : "\n\(failures) 項失敗")
exit(failures == 0 ? 0 : 1)
