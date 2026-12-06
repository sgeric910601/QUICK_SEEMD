import AppKit
import CoreText
import Foundation
import PDFKit

// 「編輯 PDF」引擎的自我檢查：產生測試 PDF → 套用修改 → 檢查舊字刪掉、新字出現、其他地方沒有改變。
// 用法：pdf-edit-check [額外的 PDF…]（額外的 PDF 只做「掃描＋改第一段文字」的檢查）
// 編譯方式見 README「開發測試」。

var failures = 0
func check(_ ok: Bool, _ message: String) {
    print(ok ? "  ✓ \(message)" : "  ✗ \(message)")
    if !ok { failures += 1 }
}

let work = ProcessInfo.processInfo.environment["KEEP_DIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory.appendingPathComponent("pdf-edit-check-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
defer { if ProcessInfo.processInfo.environment["KEEP_DIR"] == nil { try? FileManager.default.removeItem(at: work) } }

// MARK: 測試檔

/// 一頁 A4：標題、說明文字、4×3 有框線的表格（虛構資料）、表格後的段落。
func makeSample(_ url: URL) {
    var media = CGRect(x: 0, y: 0, width: 595, height: 842)
    let ctx = CGContext(url as CFURL, mediaBox: &media, nil)!
    ctx.beginPage(mediaBox: &media)
    func text(_ s: String, _ x: CGFloat, _ y: CGFloat, font: String = "Helvetica", size: CGFloat = 12) {
        let f = CTFontCreateWithName(font as CFString, size, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.init(kCTFontAttributeName as String): f]))
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, ctx)
    }
    text("Quarterly Report", 72, 770, font: "Helvetica-Bold", size: 20)
    text("季度報表（虛構資料）", 72, 740, font: "PingFangTC-Regular", size: 14)
    let rows = [["部門", "Item", "Q1", "Q2"], ["業務部", "Domestic", "1,200", "1,350"], ["研發部", "Overseas", "800", "920"]]
    let colX: [CGFloat] = [72, 172, 302, 402, 502]
    let rowY: [CGFloat] = [700, 670, 640, 610]
    ctx.setStrokeColor(CGColor(gray: 0, alpha: 1))
    ctx.setLineWidth(1)
    for y in rowY { ctx.move(to: CGPoint(x: colX.first!, y: y)); ctx.addLine(to: CGPoint(x: colX.last!, y: y)) }
    for x in colX { ctx.move(to: CGPoint(x: x, y: rowY.first!)); ctx.addLine(to: CGPoint(x: x, y: rowY.last!)) }
    ctx.strokePath()
    for (r, row) in rows.enumerated() {
        for (c, cell) in row.enumerated() {
            let cjk = cell.unicodeScalars.contains { $0.value > 0x2E80 }
            text(cell, colX[c] + 8, rowY[r] - 20, font: cjk ? "PingFangTC-Regular" : "Helvetica")
        }
    }
    text("Contact: example@example.com  Total due 4,270", 72, 570)
    text("備註：以上金額單位為新台幣千元。", 72, 545, font: "PingFangTC-Regular")
    ctx.endPage()
    ctx.closePDF()
}

func render(_ url: URL, scale: CGFloat = 2) -> CGImage? {
    guard let doc = CGPDFDocument(url as CFURL), let page = doc.page(at: 1) else { return nil }
    let box = page.getBoxRect(.mediaBox)
    let w = Int(box.width * scale), h = Int(box.height * scale)
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.scaleBy(x: scale, y: scale)
    ctx.translateBy(x: -box.minX, y: -box.minY)
    ctx.drawPDFPage(page)
    return ctx.makeImage()
}

/// 兩張渲染圖在「排除區域」以外不同的像素比例。
func differenceOutside(_ a: CGImage, _ b: CGImage, exclude: [CGRect], scale: CGFloat = 2) -> Double {
    guard a.width == b.width, a.height == b.height,
          let da = a.dataProvider?.data as Data?, let db = b.dataProvider?.data as Data? else { return 1 }
    let pa = [UInt8](da), pb = [UInt8](db)
    var diff = 0, total = 0
    for y in 0..<a.height {
        for x in 0..<a.width {
            let point = CGPoint(x: CGFloat(x) / scale, y: CGFloat(a.height - 1 - y) / scale)
            if exclude.contains(where: { $0.insetBy(dx: -2, dy: -2).contains(point) }) { continue }
            total += 1
            let i = (y * a.bytesPerRow) + x * 4
            if abs(Int(pa[i]) - Int(pb[i])) > 40 || abs(Int(pa[i + 1]) - Int(pb[i + 1])) > 40 || abs(Int(pa[i + 2]) - Int(pb[i + 2])) > 40 { diff += 1 }
        }
    }
    return total == 0 ? 1 : Double(diff) / Double(total)
}

func segment(_ scan: PTPageScan, page: PDFPage, matching text: String) -> PTTextSegment? {
    scan.segments().first { PTEditor.normalized(page.selection(for: $0.rect)?.string ?? "") == PTEditor.normalized(text) }
}

func replaceEdit(_ seg: PTTextSegment, original: String, with text: String) -> PTTextEdit {
    var e = PTTextEdit(page: 0, kind: .replace(keys: seg.keys, original: original), rect: seg.rect)
    e.text = text
    e.origin = seg.origin
    e.fontSize = seg.size
    e.fontName = seg.font?.baseName
    e.bold = seg.font?.bold ?? false
    return e
}

// MARK: 1. 掃描與分段

let sample = work.appendingPathComponent("sample.pdf")
makeSample(sample)
let doc = PDFDocument(url: sample)!
let page = doc.page(at: 0)!
print("1. 掃描與分段")
let scan = try PTTextScanner.scan(doc.documentRef!.page(at: 1)!)
let segments = scan.segments()
let texts = segments.map { PTEditor.normalized(page.selection(for: $0.rect)?.string ?? "") }
check(scan.opaque.isEmpty, "所有文字都能定位（無法編輯：\(scan.opaque.count)）")
for expected in ["1,200", "1,350", "Domestic", "業務部", "Q1", "Q2"] {
    check(texts.contains(expected), "表格的「\(expected)」是獨立的一段")
}

// MARK: 2. 修改表格裡的數字

print("2. 修改表格數字 1,200 → 9,999")
let out1 = work.appendingPathComponent("edited.pdf")
if let seg = segment(scan, page: page, matching: "1,200") {
    try PTEditor.apply([replaceEdit(seg, original: "1,200", with: "9,999")], to: sample, output: out1)
    let result = PDFDocument(url: out1)!.page(at: 0)!.string ?? ""
    check(!result.contains("1,200"), "舊數字已從文字層刪除")
    check(result.contains("9,999"), "新數字出現在文字層")
    for keep in ["1,350", "Domestic", "業務部", "800", "920", "季度報表"] { check(result.contains(keep), "其他文字「\(keep)」還在") }
    if let a = render(sample), let b = render(out1) {
        let d = differenceOutside(a, b, exclude: [seg.rect.union(PTEditRenderer.textFrame(replaceEdit(seg, original: "", with: "9,999")))])
        check(d < 0.0005, String(format: "修改範圍以外的畫面沒有改變（差異 %.4f%%）", d * 100))
    }
    let editedDoc = PDFDocument(url: out1)!
    let fresh = try PTTextScanner.scan(editedDoc.documentRef!.page(at: 1)!)
    check(fresh.opaque.isEmpty, "修改後的頁面仍然全部可以編輯")
    let segs2 = fresh.segments().map { PTEditor.normalized(editedDoc.page(at: 0)!.selection(for: $0.rect)?.string ?? "") }
    check(segs2.contains("9,999") && segs2.contains("1,350"), "原位置那段只剩新文字，隔壁格仍是獨立一段")
    check(fresh.segments().allSatisfy { s in !s.glyphs.contains { $0.font.baseName.isEmpty } }, "新文字有正常的字型資料")

    // 存檔後再改一次（改剛剛新增的文字）
    let out1b = work.appendingPathComponent("edited-twice.pdf")
    if let seg2 = segment(fresh, page: editedDoc.page(at: 0)!, matching: "9,999") {
        var again = replaceEdit(seg2, original: "9,999", with: "8,888")
        again.page = 0
        try PTEditor.apply([again], to: out1, output: out1b)
        let t = PDFDocument(url: out1b)!.page(at: 0)!.string ?? ""
        check(!t.contains("9,999") && t.contains("8,888") && t.contains("1,350"), "存檔後可以再次修改（9,999 → 8,888）")
    } else {
        check(false, "再開啟後找不到「9,999」這段")
    }
} else {
    check(false, "找不到「1,200」這段")
}

// MARK: 3. 修改中文

print("3. 修改中文 業務部 → 行銷部")
let out2 = work.appendingPathComponent("edited-cjk.pdf")
if let seg = segment(scan, page: page, matching: "業務部") {
    try PTEditor.apply([replaceEdit(seg, original: "業務部", with: "行銷部")], to: sample, output: out2)
    let result = PDFDocument(url: out2)!.page(at: 0)!.string ?? ""
    check(!result.contains("業務部"), "舊文字已刪除")
    check(result.contains("行銷部"), "新文字出現")
    check(result.contains("研發部"), "同欄其他文字還在")
} else {
    check(false, "找不到「業務部」這段")
}

// MARK: 4. 塗白

print("4. 塗白一整行")
let out3 = work.appendingPathComponent("whiteout.pdf")
let contactLine = segments.filter { abs($0.origin.y - 570) < 2 }.reduce(CGRect.null) { $0.union($1.rect) }
var white = PTTextEdit(page: 0, kind: .whiteout, rect: contactLine.insetBy(dx: -2, dy: -2))
white.text = ""
try PTEditor.apply([white], to: sample, output: out3)
let r3 = PDFDocument(url: out3)!.page(at: 0)!.string ?? ""
check(!r3.contains("example@example.com"), "塗白範圍內的文字已刪除（不只是蓋住）")
check(r3.contains("備註"), "範圍外的文字還在")

// MARK: 5. 新增文字

print("5. 新增文字")
let out4 = work.appendingPathComponent("added.pdf")
var add = PTTextEdit(page: 0, kind: .add, rect: .zero)
add.text = "已核准 Approved"
add.origin = CGPoint(x: 400, y: 770)
add.fontSize = 16
add.color = PTColor(r: 0.8, g: 0.1, b: 0.1)
try PTEditor.apply([add], to: sample, output: out4)
let r4 = PDFDocument(url: out4)!.page(at: 0)!.string ?? ""
check(r4.contains("已核准") && r4.contains("Approved"), "新增的文字可以搜尋")
check(r4.contains("Quarterly Report") && r4.contains("1,200"), "原內容都還在")

// MARK: 5b. 審查時發現的情況

print("5b. 連結、權限、重複數字、旋轉頁面、書籤")
do {
    // 塗白範圍上的 mailto 連結要一起拿掉
    let linked = work.appendingPathComponent("linked.pdf")
    let d = PDFDocument(url: sample)!
    let link = PDFAnnotation(bounds: contactLine, forType: .link, withProperties: nil)
    link.url = URL(string: "mailto:example@example.com")
    d.page(at: 0)!.addAnnotation(link)
    // 這版系統的 PDFKit 寫檔時不會保留書籤，所以連結用 PDFKit 加，書籤與標題再用 PTPDFWriter 補上
    let linkedBase = work.appendingPathComponent("linked-base.pdf")
    d.write(to: linkedBase)
    let baseDoc = PDFDocument(url: linkedBase)!
    let bookmarkWriter = PTPDFWriter()
    bookmarkWriter.retain(baseDoc)
    for i in 0..<baseDoc.pageCount { bookmarkWriter.addPage(baseDoc.documentRef!.page(at: i + 1)!) }
    bookmarkWriter.outline = [PTOutlineNode(title: "1,200 明細", page: 0, point: CGPoint(x: 72, y: 700), open: false, children: [])]
    bookmarkWriter.info = ["Title": "報表 1,200"]
    try bookmarkWriter.write(to: linked)
    check(PDFDocument(url: linked)?.outlineRoot?.child(at: 0)?.label == "1,200 明細", "測試檔本身帶有書籤")
    let outLink = work.appendingPathComponent("linked-out.pdf")
    try PTEditor.apply([white], to: linked, output: outLink)
    let raw = String(decoding: try Data(contentsOf: outLink), as: UTF8.self)
    check(!raw.contains("example@example.com"), "塗白範圍上的連結網址已移除")

    // 書籤與文件標題跟著改
    let ls = try PTTextScanner.scan(PDFDocument(url: linked)!.documentRef!.page(at: 1)!)
    if let seg = segment(ls, page: PDFDocument(url: linked)!.page(at: 0)!, matching: "1,200") {
        let outBM = work.appendingPathComponent("bookmark-out.pdf")
        try PTEditor.apply([replaceEdit(seg, original: "1,200", with: "9,999")], to: linked, output: outBM)
        let r = PDFDocument(url: outBM)!
        check(r.outlineRoot?.child(at: 0)?.label == "9,999 明細", "書籤標題跟著改成新文字")
        check((r.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String) == "報表 9,999", "文件標題跟著改成新文字")

        // 新文字裡出現兩次原文（12 → 1212 這類）可以正常儲存
        let outTwice = work.appendingPathComponent("twice-out.pdf")
        do {
            try PTEditor.apply([replaceEdit(seg, original: "1,200", with: "1,2001,200")], to: linked, output: outTwice)
            check(true, "新文字含原文兩次也能儲存")
        } catch {
            check(false, "新文字含原文兩次也能儲存（\(error)）")
        }
    }

    // 設有權限限制的檔案要先解鎖
    let restricted = work.appendingPathComponent("restricted.pdf")
    PDFDocument(url: sample)!.write(to: restricted, withOptions: [.ownerPasswordOption: "owner-pw-example", .accessPermissionsOption: 0])
    do {
        try PTEditor.apply([add], to: restricted, output: work.appendingPathComponent("restricted-out.pdf"))
        check(false, "設有權限限制的檔案不會被直接修改")
    } catch {
        check(true, "設有權限限制的檔案不會被直接修改")
    }

    // 旋轉 90° 的頁面：新增的文字要沿畫面方向
    let rotated = work.appendingPathComponent("rotated.pdf")
    let rd = PDFDocument(url: sample)!
    rd.page(at: 0)!.rotation = 90
    rd.write(to: rotated)
    var radd = add
    radd.rotation = 90
    radd.text = "ROTATED"
    let outRot = work.appendingPathComponent("rotated-out.pdf")
    try PTEditor.apply([radd], to: rotated, output: outRot)
    let rs = try PTTextScanner.scan(CGPDFDocument(outRot as CFURL)!.page(at: 1)!)
    let newGlyphs = rs.glyphs.filter { abs($0.origin.x - radd.origin.x) < 2 && $0.origin.y >= radd.origin.y - 1 }
    let run = newGlyphs.reduce(CGRect.null) { $0.union($1.box) }
    check(newGlyphs.count >= 7 && run.height > run.width, "旋轉頁面上的新文字依畫面方向排列（在頁面座標中是直的）")
} catch {
    check(false, "5b 執行失敗：\(error)")
}

// MARK: 6. 解析器的強韌度

print("6. 解析器：變造過的內容不會當掉")
var rng = SystemRandomNumberGenerator()
let base = [UInt8](scan.content)
var parsed = 0
for round in 0..<3000 {
    var bytes = base
    let edits = Int.random(in: 1...20, using: &rng)
    for _ in 0..<edits where !bytes.isEmpty {
        let i = Int.random(in: 0..<bytes.count, using: &rng)
        switch round % 4 {
        case 0: bytes[i] = UInt8.random(in: 0...255, using: &rng)
        case 1: bytes.insert(contentsOf: Array("(([[<<<".utf8).shuffled(), at: i)
        case 2: bytes.removeSubrange(i..<min(bytes.count, i + Int.random(in: 1...50, using: &rng)))
        default: bytes.insert(contentsOf: Array("BI /W 1 ID \u{0}\u{1}".utf8), at: i)
        }
    }
    if (try? PTContentParser.parse(Data(bytes))) != nil { parsed += 1 }
    _ = PTFontLoader.parseCMap(Data(bytes))
}
check(true, "3000 份變造內容都沒有當掉（其中 \(parsed) 份仍可解析）")

// MARK: 6b. 驗證邏輯本身（審查指出的缺口：驗證不能被騙過）

/// 手工組一份最小的 PDF：每個字串是一頁的內容串流。資源裡有 /F1 字型與 /P1 具名屬性（共用）。
func buildPDF(contents: [String], rotate: Int = 0, sharedActualText: String? = nil, catalogExtra: String = "", pageExtra: String = "", extraObjects: [String] = []) -> Data {
    var objects = [
        "<< /Type /Catalog /Pages 2 0 R \(catalogExtra) >>",
        "<< /Type /Pages /Kids [\(contents.indices.map { "\(6 + 2 * $0) 0 R" }.joined(separator: " "))] /Count \(contents.count) >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        "<< /Font << /F1 3 0 R >> /Properties << /P1 5 0 R >> >>",
        sharedActualText.map { "<< /ActualText (\($0)) >>" } ?? "<< >>",
    ]
    for (i, c) in contents.enumerated() {
        objects.append("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Rotate \(rotate) /Contents \(7 + 2 * i) 0 R /Resources 4 0 R \(pageExtra) >>")
        objects.append("<< /Length \(c.utf8.count) >>\nstream\n\(c)\nendstream")
    }
    objects += extraObjects
    var out = Data("%PDF-1.7\n".utf8)
    var offsets: [Int] = []
    for (i, o) in objects.enumerated() {
        offsets.append(out.count)
        out.append(Data("\(i + 1) 0 obj\n\(o)\nendobj\n".utf8))
    }
    let xref = out.count
    var table = "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
    for off in offsets { table += String(format: "%010d 00000 n \n", off) }
    table += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
    out.append(Data(table.utf8))
    return out
}

/// 結果檔裡（原始位元組與每頁解開後的內容串流）有沒有出現某段文字。
func fileContains(_ secret: String, _ url: URL) -> Bool {
    if let data = try? Data(contentsOf: url), String(decoding: data, as: UTF8.self).contains(secret) { return true }
    guard let d = PDFDocument(url: url) else { return false }
    for i in 0..<d.pageCount {
        guard let p = d.documentRef?.page(at: i + 1), let s = try? PTTextScanner.scan(p) else { continue }
        if String(decoding: s.content, as: UTF8.self).contains(secret) { return true }
    }
    return false
}

/// 某一頁的 /Properties 資源裡，有沒有帶替代文字（ActualText）的項目。
func pageHasActualTextProperty(_ url: URL, page index: Int) -> Bool {
    guard let d = PDFDocument(url: url), let p = d.documentRef?.page(at: index + 1),
          let resources = PTTextScanner.inheritedResources(p) else { return false }
    var props: CGPDFDictionaryRef?
    guard CGPDFDictionaryGetDictionary(resources, "Properties", &props), let props else { return false }
    var found = false
    CGPDFDictionaryApplyBlock(props, { _, object, info in
        var dict: CGPDFDictionaryRef?
        var o: CGPDFObjectRef?
        if CGPDFObjectGetValue(object, .dictionary, &dict), let dict, CGPDFDictionaryGetObject(dict, "ActualText", &o) {
            info!.assumingMemoryBound(to: Bool.self).pointee = true
        }
        return true
    }, &found)
    return found
}

func writeTemp(_ data: Data, _ name: String) -> URL {
    let url = work.appendingPathComponent(name)
    try? data.write(to: url)
    return url
}

/// 套用修改；回傳是否成功（被拒絕存檔也算一種安全的結果）。
func tryApply(_ edits: [PTTextEdit], to input: URL, output: URL) -> Bool {
    do { try PTEditor.apply(edits, to: input, output: output); return true } catch { return false }
}

print("6b. 驗證邏輯：不能被騙過")
do {
    // A. 範圍內剩下的字和新文字「字數相同但內容不同」：舊字沒刪、新字沒寫，驗證必須擋下
    let src = writeTemp(buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (Hello) Tj ET"]), "verify-a.pdf")
    let d = PDFDocument(url: src)!
    let s = try PTTextScanner.scan(d.documentRef!.page(at: 1)!)
    if let seg = segment(s, page: d.page(at: 0)!, matching: "Hello") {
        let edit = replaceEdit(seg, original: "Hello", with: "WORLD")   // 同樣 5 個字
        var rejected = false
        do { try PTEditor.verify(result: d, original: d, byPage: [0: [edit]], removedTexts: [0: ["Hello"]]) } catch { rejected = true }
        check(rejected, "A. 舊字原封不動、新文字字數相同時，驗證會擋下")
        // A2. 新文字比原範圍長（字大、字多），而且用的字跟舊字一樣：整串字數當額度的話，舊字原封不動也會過關
        var long = replaceEdit(seg, original: "Hello", with: "Helloooooooo")
        long.fontSize = 40
        var rejectedLong = false
        do { try PTEditor.verify(result: d, original: d, byPage: [0: [long]], removedTexts: [0: ["Hello"]]) } catch { rejectedLong = true }
        check(rejectedLong, "A2. 新文字超出原範圍時，額度只算範圍內的新字，舊字殘留會被擋下")
    } else { check(false, "A. 找不到測試文字") }

    // B. 只有一個字元的修改也要驗證
    let one = writeTemp(buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (7) Tj ET"]), "verify-b.pdf")
    let d1 = PDFDocument(url: one)!
    let s1 = try PTTextScanner.scan(d1.documentRef!.page(at: 1)!)
    if let seg = segment(s1, page: d1.page(at: 0)!, matching: "7") {
        let edit = replaceEdit(seg, original: "7", with: "8")
        var rejected = false
        do { try PTEditor.verify(result: d1, original: d1, byPage: [0: [edit]], removedTexts: [0: ["7"]]) } catch { rejected = true }
        check(rejected, "B. 單一字元沒刪掉時，驗證會擋下")
    } else { check(false, "B. 找不到單字元測試文字") }

    // C. 空白處塗白不能被誤擋（蓋住圖片等正當用途）
    let blank = work.appendingPathComponent("blank-out.pdf")
    var white = PTTextEdit(page: 0, kind: .whiteout, rect: CGRect(x: 300, y: 100, width: 100, height: 40))
    white.origin = .zero
    check(tryApply([white], to: sample, output: blank), "C. 沒有文字的區域塗白可以儲存")

    // D. BDC 沒有 EMC：替代文字的範圍算不出來，舊字不能殘留
    let open = writeTemp(buildPDF(contents: ["/Span << /ActualText (OLDSECRET) >> BDC BT /F1 14 Tf 72 700 Td (Hello) Tj ET"]), "unbalanced.pdf")
    let dOpen = PDFDocument(url: open)!
    let sOpen = try PTTextScanner.scan(dOpen.documentRef!.page(at: 1)!)
    if let seg = segment(sOpen, page: dOpen.page(at: 0)!, matching: "Hello") {
        let out = work.appendingPathComponent("unbalanced-out.pdf")
        let saved = tryApply([replaceEdit(seg, original: "Hello", with: "World")], to: open, output: out)
        check(!saved || !fileContains("OLDSECRET", out), "D. 沒有 EMC 的替代文字不會殘留（拒存或清除）")
    } else { check(false, "D. 找不到測試文字") }

    // E. 兩頁共用同一份 /Properties：改第一頁，第一頁不能留舊替代文字，第二頁不能被弄壞
    let shared = writeTemp(buildPDF(contents: [
        "/Span /P1 BDC BT /F1 14 Tf 72 700 Td (Hello) Tj ET EMC",
        "/Span /P1 BDC BT /F1 14 Tf 72 700 Td (Other) Tj ET EMC",
    ], sharedActualText: "OLDSECRET"), "shared.pdf")
    let dShared = PDFDocument(url: shared)!
    let sShared = try PTTextScanner.scan(dShared.documentRef!.page(at: 1)!)
    if let seg = segment(sShared, page: dShared.page(at: 0)!, matching: "Hello") {
        let out = work.appendingPathComponent("shared-out.pdf")
        if tryApply([replaceEdit(seg, original: "Hello", with: "World")], to: shared, output: out) {
            check(!pageHasActualTextProperty(out, page: 0), "E. 第一頁的資源裡不再有舊替代文字")
            check(PDFDocument(url: out)?.page(at: 1)?.string?.contains("Other") == true, "E. 第二頁的文字還在")
            check(pageHasActualTextProperty(out, page: 1), "E. 第二頁自己的替代文字沒有被弄掉")
        } else { check(true, "E. 共用資源的頁面被拒絕儲存（安全）") }
    } else { check(false, "E. 找不到測試文字") }

    // F. 旋轉過的頁面：改字與塗白都要真的刪掉舊字
    for angle in [90, 180, 270] {
        let rotated = writeTemp(buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (Hello) Tj ET BT /F1 14 Tf 72 600 Td (Other) Tj ET"], rotate: angle), "rot\(angle).pdf")
        let dr = PDFDocument(url: rotated)!
        let sr = try PTTextScanner.scan(dr.documentRef!.page(at: 1)!)
        if let seg = segment(sr, page: dr.page(at: 0)!, matching: "Hello") {
            let out = work.appendingPathComponent("rot\(angle)-replace.pdf")
            if tryApply([replaceEdit(seg, original: "Hello", with: "Howdy")], to: rotated, output: out) {
                let t = PDFDocument(url: out)?.page(at: 0)?.string ?? ""
                check(!t.contains("Hello") && t.contains("Howdy") && t.contains("Other"), "F. 旋轉 \(angle)° 的頁面改字")
            } else { check(false, "F. 旋轉 \(angle)° 的頁面改字被拒絕") }
        } else { check(false, "F. 旋轉 \(angle)° 找不到測試文字") }
        if let seg = segment(sr, page: dr.page(at: 0)!, matching: "Other") {
            let out = work.appendingPathComponent("rot\(angle)-white.pdf")
            let w = PTTextEdit(page: 0, kind: .whiteout, rect: seg.rect)
            if tryApply([w], to: rotated, output: out) {
                let t = PDFDocument(url: out)?.page(at: 0)?.string ?? ""
                check(!t.contains("Other") && t.contains("Hello"), "F. 旋轉 \(angle)° 的頁面塗白")
            } else { check(false, "F. 旋轉 \(angle)° 的頁面塗白被拒絕") }
        }
    }
}

// MARK: 6c. 拼版（N-Up、小冊子）

print("6c. 拼版：每張多頁、小冊子")
do {
    func labels(_ n: Int, rotate: Int = 0) -> Data {
        buildPDF(contents: (1...n).map { "BT /F1 14 Tf 72 700 Td (Page\($0)) Tj ET" }, rotate: rotate)
    }
    func run(_ pdf: URL, _ layout: PTNUpLayout, paper: PTSheetPaper = .same, orientation: PTSheetOrientation = .auto) async throws -> PDFDocument {
        let dir = work.appendingPathComponent("nup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let outs = try await PTNUpSession.job(layout: layout, paper: paper, orientation: orientation, borders: true)
            .run([pdf], ToolContext(output: .folder(dir), progress: { _, _ in }))
        return PDFDocument(url: outs[0])!
    }
    /// 某一頁的某個區塊（0…1 的比例，左下為原點）裡的文字。
    func text(_ page: PDFPage, x: ClosedRange<CGFloat>, y: ClosedRange<CGFloat>) -> String {
        let b = page.bounds(for: .mediaBox)
        let r = CGRect(x: b.minX + b.width * x.lowerBound, y: b.minY + b.height * y.lowerBound, width: b.width * (x.upperBound - x.lowerBound), height: b.height * (y.upperBound - y.lowerBound))
        return PTEditor.normalized(page.selection(for: r)?.string ?? "")
    }

    let five = writeTemp(labels(5), "five.pdf")
    let four = try await run(five, .four)
    check(four.pageCount == 2, "5 頁用每張 4 頁：2 張紙（實際 \(four.pageCount)）")
    if four.pageCount == 2, let p = four.page(at: 0) {
        let size = p.bounds(for: .mediaBox).size
        check(abs(size.width - 595) < 1 && abs(size.height - 842) < 1, "4 頁一張用直向、與原檔同大小")
        check(text(p, x: 0...0.5, y: 0.5...1).contains("Page1") && text(p, x: 0.5...1, y: 0.5...1).contains("Page2")
              && text(p, x: 0...0.5, y: 0...0.5).contains("Page3") && text(p, x: 0.5...1, y: 0...0.5).contains("Page4"),
              "四個象限依序是第 1、2（上排）和 3、4（下排）頁")
        check(four.page(at: 1)?.string?.contains("Page5") == true && four.page(at: 1)?.string?.contains("Page4") == false, "第二張只有第 5 頁")
        check(four.page(at: 0)?.string?.contains("Page1Page2") == false, "文字層保留（可搜尋、沒有黏在一起）")
    }

    let two = try await run(five, .two)
    check(two.pageCount == 3, "5 頁用每張 2 頁：3 張紙（實際 \(two.pageCount)）")
    if let p = two.page(at: 0) {
        let size = p.bounds(for: .mediaBox).size
        check(size.width > size.height, "2 頁一張自動用橫向")
        check(text(p, x: 0...0.5, y: 0...1).contains("Page1") && text(p, x: 0.5...1, y: 0...1).contains("Page2"), "左邊第 1 頁、右邊第 2 頁")
    }

    let six = writeTemp(labels(6), "six.pdf")
    let booklet = try await run(six, .booklet)
    check(booklet.pageCount == 4, "6 頁小冊子補成 8 頁：4 面（實際 \(booklet.pageCount)）")
    if booklet.pageCount == 4 {
        // 每面的 (左, 右)：8 頁的小冊子是 (8,1) (2,7) (6,3) (4,5)，7、8 是補的空白頁
        let expected: [(String?, String?)] = [(nil, "Page1"), ("Page2", nil), ("Page6", "Page3"), ("Page4", "Page5")]
        for (i, e) in expected.enumerated() {
            guard let p = booklet.page(at: i) else { continue }
            let left = text(p, x: 0...0.5, y: 0...1), right = text(p, x: 0.5...1, y: 0...1)
            let ok = (e.0.map { left == $0 } ?? left.isEmpty) && (e.1.map { right == $0 } ?? right.isEmpty)
            check(ok, "小冊子第 \(i + 1) 面：左 \(e.0 ?? "空白")、右 \(e.1 ?? "空白")")
        }
    }

    for angle in [90, 180, 270] {
        let rotated = writeTemp(labels(2, rotate: angle), "nup-rot\(angle).pdf")
        let out = try await run(rotated, .two)
        if let p = out.page(at: 0), let sel = p.selection(for: p.bounds(for: .mediaBox)) {
            // 第一格：直向紙是上半、橫向紙是左半（旋轉 90／270 度的頁面顯示出來是橫向，自動選直向紙上下疊放）
            let b = p.bounds(for: .mediaBox)
            let portraitSheet = b.height > b.width
            let region = portraitSheet ? CGRect(x: 0, y: b.height / 2, width: b.width, height: b.height / 2) : CGRect(x: 0, y: 0, width: b.width / 2, height: b.height)
            let first = p.selection(for: region)
            let box = first?.bounds(for: p) ?? .zero
            // 原頁旋轉 90／270 度時文字是直的，180 度是橫的（顛倒）；拼版後方向要維持。只選第一格就只拿到第 1 頁，表示它在第一格裡
            let vertical = angle != 180
            check((vertical ? box.height > box.width : box.width > box.height) && PTEditor.normalized(first?.string ?? "") == "Page1",
                  "旋轉 \(angle)° 的頁面拼版後方向維持、第 1 頁在第一格")
            check(!(sel.string ?? "").isEmpty, "旋轉 \(angle)° 的頁面拼版後仍有文字層")
        } else { check(false, "旋轉 \(angle)° 的頁面拼版失敗") }
    }
}

// MARK: 6d. 裁切頁面

print("6d. 裁切頁面")
do {
    func crop(_ pdf: URL, mode: PTCropMode = .margins, top: Double = 0, bottom: Double = 0, left: Double = 0, right: Double = 0, padding: Double = 5, pages: String = "") async throws -> PDFDocument {
        let dir = work.appendingPathComponent("crop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let outs = try await PTCropSession.job(mode: mode, top: top, bottom: bottom, left: left, right: right, padding: padding, pages: pages)
            .run([pdf], ToolContext(output: .folder(dir), progress: { _, _ in }))
        return PDFDocument(url: outs[0])!
    }
    func box(_ d: PDFDocument, _ page: Int, _ kind: CGPDFBox = .cropBox) -> CGRect { d.documentRef!.page(at: page + 1)!.getBoxRect(kind) }
    func close(_ a: CGRect, _ b: CGRect, _ tol: CGFloat = 0.6) -> Bool {
        abs(a.minX - b.minX) < tol && abs(a.minY - b.minY) < tol && abs(a.width - b.width) < tol && abs(a.height - b.height) < tol
    }
    let mm = PTCropGeometry.mm
    let plain = writeTemp(buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (Hello) Tj ET", "BT /F1 14 Tf 72 700 Td (Second) Tj ET"]), "crop-plain.pdf")

    let m = try await crop(plain, top: 20, bottom: 20, left: 20, right: 20)
    check(close(box(m, 0), CGRect(x: 20 * mm, y: 20 * mm, width: 595 - 40 * mm, height: 842 - 40 * mm)), "四邊各裁 20 公釐：裁切框的位置與大小正確")
    check(close(box(m, 0, .mediaBox), CGRect(x: 0, y: 0, width: 595, height: 842)), "頁面本身（MediaBox）沒有動")
    check(m.page(at: 0)?.string?.contains("Hello") == true && m.pageCount == 2, "文字層保留、頁數不變")

    let asym = try await crop(plain, top: 0, bottom: 0, left: 30, right: 0)
    check(close(box(asym, 0), CGRect(x: 30 * mm, y: 0, width: 595 - 30 * mm, height: 842)), "只裁左邊")

    // 旋轉 90 度的頁面：顯示的左邊是頁面座標的底部
    let rotated = writeTemp(buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (Hello) Tj ET"], rotate: 90), "crop-rot.pdf")
    let r = try await crop(rotated, left: 100 / Double(mm))
    check(close(box(r, 0), CGRect(x: 0, y: 100, width: 595, height: 742)), "旋轉 90° 的頁面：畫面左邊對應頁面座標的底部")
    let r270 = try await crop(writeTemp(buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (Hello) Tj ET"], rotate: 270), "crop-rot270.pdf"), left: 100 / Double(mm))
    check(close(box(r270, 0), CGRect(x: 0, y: 0, width: 595, height: 742)), "旋轉 270° 的頁面：畫面左邊對應頁面座標的頂部")
    let r180 = try await crop(writeTemp(buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (Hello) Tj ET"], rotate: 180), "crop-rot180.pdf"), left: 100 / Double(mm))
    check(close(box(r180, 0), CGRect(x: 0, y: 0, width: 495, height: 842)), "旋轉 180° 的頁面：畫面左邊對應頁面座標的右邊")

    let only2 = try await crop(plain, top: 20, bottom: 20, left: 20, right: 20, pages: "2")
    check(close(box(only2, 0), CGRect(x: 0, y: 0, width: 595, height: 842)) && close(box(only2, 1), box(m, 0)), "只裁第 2 頁，第 1 頁不變")

    let auto = try await crop(plain, mode: .auto, padding: 5)
    let content = auto.page(at: 0)!.selection(for: auto.page(at: 0)!.bounds(for: .mediaBox))?.bounds(for: auto.page(at: 0)!) ?? .zero
    let ab = box(auto, 0)
    check(ab.width < 150 && ab.height < 100 && ab.insetBy(dx: -1, dy: -1).contains(content), "自動去空白邊：只留下內容加上留白（\(Int(ab.width))×\(Int(ab.height))）")
    check(auto.page(at: 0)?.string?.contains("Hello") == true, "自動裁切後文字層保留")

    var tooBig = false
    do { _ = try await crop(plain, top: 200, bottom: 200) } catch { tooBig = true }
    check(tooBig, "裁過頭（剩不到 1.5 公分）會回報錯誤")
    var blankFailed = false
    do { _ = try await crop(writeTemp(buildPDF(contents: [""]), "crop-blank.pdf"), mode: .auto) } catch { blankFailed = true }
    check(blankFailed, "整份空白時自動裁切會回報找不到內容")
}

// MARK: 6e. 編輯書籤

print("6e. 編輯書籤")
do {
    let three = writeTemp(buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (Alpha) Tj ET", "BT /F1 14 Tf 72 700 Td (Beta) Tj ET", "BT /F1 14 Tf 72 700 Td (Gamma) Tj ET"]), "bm-three.pdf")
    func apply(_ text: String, to input: URL) async throws -> PDFDocument {
        let dir = work.appendingPathComponent("bm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let outs = try await PTBookmarksSession.job(text: text).run([input], ToolContext(output: .folder(dir), progress: { _, _ in }))
        return PDFDocument(url: outs[0])!
    }
    let text = "第一章 | 1\n  1.1 小節 | 2\n第二章 | 3"
    let out = try await apply(text, to: three)
    let root = out.outlineRoot
    check(root?.numberOfChildren == 2 && root?.child(at: 0)?.label == "第一章" && root?.child(at: 1)?.label == "第二章", "兩個頂層書籤")
    check(root?.child(at: 0)?.numberOfChildren == 1 && root?.child(at: 0)?.child(at: 0)?.label == "1.1 小節", "縮排兩個空格成為子書籤")
    let target = root?.child(at: 0)?.child(at: 0)?.destination?.page
    check(target.map { out.index(for: $0) } == 1 && root?.child(at: 1)?.destination?.page.map { out.index(for: $0) } == 2, "書籤跳到正確的頁面")
    check(out.pageCount == 3 && out.page(at: 1)?.string?.contains("Beta") == true, "頁面與文字層沒有動")
    check(PTBookmarksText.format(PTOutline.nodes(from: out, map: { $0 })) == text, "讀回來的文字和輸入一致（往返）")

    // 已有書籤的檔案：整份換成新的
    let replaced = try await apply("只剩一個 | 2", to: writeTemp(try Data(contentsOf: out.documentURL!), "bm-has.pdf"))
    check(replaced.outlineRoot?.numberOfChildren == 1 && replaced.outlineRoot?.child(at: 0)?.label == "只剩一個", "原有書籤被新的取代")
    let cleared = try await apply("  \n", to: writeTemp(try Data(contentsOf: out.documentURL!), "bm-clear.pdf"))
    check((cleared.outlineRoot?.numberOfChildren ?? 0) == 0, "清空文字就移除所有書籤")

    func parseError(_ s: String) -> String? { do { _ = try PTBookmarksText.parse(s, pageCount: 3); return nil } catch { return "\(error)" } }
    check(parseError("A | 9")?.contains("第 1 行") == true, "頁碼超過頁數會指出是哪一行")
    check(parseError("A")?.contains("頁碼") == true, "缺少頁碼會報錯")
    check(parseError("A | 1\n      B | 2")?.contains("縮排太深") == true, "縮排一次跳太多層會報錯")
    check(parseError(" | 1")?.contains("標題") == true, "標題空白會報錯")
    check((try? PTBookmarksText.parse("A | 1\n\tB | 2", pageCount: 3))?.map(\.depth) == [0, 1], "Tab 也能當縮排")
    check((try? PTBookmarksText.parse("A｜B ｜ 2", pageCount: 3))?.first?.title == "A｜B", "標題裡有直線符號時以最後一個為頁碼分隔")
    check(parseError(String(repeating: "A | 1\n", count: 20_001))?.contains("太多") == true, "書籤行數有上限")
    check(parseError(String(repeating: "x", count: 1_100_000))?.contains("太長") == true, "輸入長度有上限")
    let odd = PTBookmarksText.format([PTOutlineNode(title: "  前後有空白\r\n換行\u{2028}標題  ", page: 0, open: false, children: [])])
    check(odd == "前後有空白  換行 標題 | 1" || odd == "前後有空白 換行 標題 | 1" || (try? PTBookmarksText.parse(odd, pageCount: 3))?.count == 1, "標題含換行與前後空白時，讀回編輯器仍是單一行：「\(odd)」")
    var rejected = false
    do { _ = try await apply("A | 7", to: three) } catch { rejected = true }
    check(rejected, "工具執行時遇到錯誤格式會拒絕儲存")

    // 展開狀態、跳轉位置、收合節點的 /Count：文字格式表達不了，沒改動的書籤存檔後要保留
    let src = PDFDocument(url: three)!
    let nested = [PTOutlineNode(title: "A", page: 0, point: CGPoint(x: 72, y: 500), open: false, children: [
        PTOutlineNode(title: "B", page: 1, point: CGPoint(x: 72, y: 400), open: true, children: [PTOutlineNode(title: "C", page: 2, open: false, children: [])]),
    ])]
    let nestedURL = work.appendingPathComponent("bm-nested.pdf")
    let ctx = ToolContext(output: .folder(work), progress: { _, _ in })
    try PTAssemble.write((0..<src.pageCount).map { PTPageEntry(doc: src, index: $0) }, outline: nested, info: [:], to: nestedURL, context: ctx, span: 0...1)
    func firstCount(_ url: URL) -> Int? {
        // catalog 是文件內部的指標，文件物件要留著，否則讀到的是已釋放的記憶體
        guard let pdf = CGPDFDocument(url as CFURL), let cat = pdf.catalog else { return nil }
        var outlines: CGPDFDictionaryRef?, first: CGPDFDictionaryRef?, count: CGPDFInteger = 0
        guard CGPDFDictionaryGetDictionary(cat, "Outlines", &outlines), let outlines, CGPDFDictionaryGetDictionary(outlines, "First", &first), let first,
              CGPDFDictionaryGetInteger(first, "Count", &count) else { return nil }
        return withExtendedLifetime(pdf) { count }
    }
    // A 收合，展開後看得到 B 與 B 底下（已展開）的 C：共 2 個
    check(firstCount(nestedURL) == -2, "收合書籤的 /Count 是展開後看得到的子孫數（實際 \(firstCount(nestedURL).map(String.init) ?? "無")）")
    let nestedDoc = PDFDocument(url: nestedURL)!
    let roundTrip = try await apply(PTBookmarksText.format(PTOutline.nodes(from: nestedDoc, map: { $0 })), to: nestedURL)
    let b = roundTrip.outlineRoot?.child(at: 0)?.child(at: 0)
    check(b?.isOpen == true && roundTrip.outlineRoot?.child(at: 0)?.isOpen == false, "沒改動的書籤保留展開／收合狀態")
    check(b?.destination.map { abs($0.point.y - 400) < 1 } == true, "沒改動的書籤保留跳轉位置（y = \(b?.destination?.point.y ?? -1)）")

    // 讀入超過 13 層的書籤：壓在最後一層，不會一打開就存不了
    var deep = PTOutlineNode(title: "L15", page: 0, open: false, children: [])
    for d in (0..<14).reversed() { deep = PTOutlineNode(title: "L\(d)", page: 0, open: false, children: [deep]) }
    check((try? PTBookmarksText.parse(PTBookmarksText.format([deep]), pageCount: 3)) != nil, "超過 13 層的書籤讀進編輯器後仍可儲存")
}

// MARK: 6f. 修復 PDF

print("6f. 修復 PDF")
do {
    let good = buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (Alpha) Tj ET", "BT /F1 14 Tf 72 700 Td (Beta) Tj ET", "BT /F1 14 Tf 72 700 Td (Gamma) Tj ET"])
    let goodURL = writeTemp(good, "repair-good.pdf")
    check(PTRepair.structureIsValid(goodURL), "完好的測試檔通過結構檢查")
    func repair(_ url: URL) async throws -> (doc: PDFDocument, url: URL) {
        let dir = work.appendingPathComponent("repair-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let outs = try await PTRepairSession.job().run([url], ToolContext(output: .folder(dir), progress: { _, _ in }))
        return (PDFDocument(url: outs[0])!, outs[0])
    }
    let startxref = String(decoding: good, as: UTF8.self).range(of: "startxref\n", options: .backwards)!
    var badOffset = good
    badOffset.replaceSubrange(good.index(good.startIndex, offsetBy: String(decoding: good, as: UTF8.self).distance(from: String(decoding: good, as: UTF8.self).startIndex, to: startxref.upperBound))..<(good.count - 7), with: Data("99999999\n".utf8))
    let variants: [(String, Data)] = [
        ("結尾被截斷", good.prefix(good.count - 60)),
        ("startxref 指到不存在的位置", badOffset),
        ("檔頭前面多了雜訊（所有位移都錯了）", Data("junk junk\n".utf8) + good),
    ]
    for (name, data) in variants {
        let url = writeTemp(data, "repair-\(name.count).pdf")
        let damaged = !PTRepair.structureIsValid(url)
        do {
            let r = try await repair(url)
            check(damaged, "\(name)：結構檢查認得出這是壞的")
            check(r.doc.pageCount == 3 && r.doc.page(at: 2)?.string?.contains("Gamma") == true, "\(name)：救回 3 頁，文字還在")
            check(PTRepair.structureIsValid(r.url), "\(name)：輸出的檔案結構完整")
        } catch {
            check(false, "\(name)：修復失敗 \(error)")
        }
    }
    // 斷在最後一頁的內容串流中間：前面的頁面還要救得回來
    let goodText = String(decoding: good, as: UTF8.self)
    if let lastStream = goodText.range(of: "stream\nBT", options: .backwards) {
        let cut = goodText.utf8.distance(from: goodText.utf8.startIndex, to: lastStream.lowerBound.samePosition(in: goodText.utf8)!) + 12
        let url = writeTemp(good.prefix(cut), "repair-midstream.pdf")
        if let r = try? await repair(url) {
            check(r.doc.pageCount >= 2 && r.doc.page(at: 0)?.string?.contains("Alpha") == true && r.doc.page(at: 1)?.string?.contains("Beta") == true, "斷在最後一頁中間：前面的頁面救回來了（共 \(r.doc.pageCount) 頁）")
        } else { check(false, "斷在最後一頁中間：修復失敗") }
    }
    let fine = try await repair(goodURL)
    check(fine.doc.pageCount == 3 && PTRepair.structureIsValid(fine.url), "完好的檔案也能重新整理")
    var failed = false
    do { _ = try await repair(writeTemp(Data((0..<400).map { UInt8(($0 * 37 + 11) % 256) }), "repair-garbage.pdf")) } catch { failed = true }
    check(failed, "完全不是 PDF 的檔案會明確回報無法修復")
}

// MARK: 6g. 附件

print("6g. 附件：擷取與移除")
do {
    let marker = "secret-attachment-content"   // 25 個位元組
    let withAttachments = writeTemp(buildPDF(
        contents: ["BT /F1 14 Tf 72 700 Td (Alpha) Tj ET"],
        catalogExtra: "/Names << /EmbeddedFiles << /Names [(note.txt) 8 0 R (z) 11 0 R] >> /Dests << /Names [(d1) [6 0 R /Fit]] >> >>",
        pageExtra: "/Annots [10 0 R]",
        extraObjects: [
            "<< /Type /Filespec /F (note.txt) /UF (note.txt) /EF << /F 9 0 R /UF 9 0 R >> >>",
            "<< /Type /EmbeddedFile /Length 25 >>\nstream\n\(marker)\nendstream",
            "<< /Type /Annot /Subtype /FileAttachment /Rect [10 10 30 30] /FS 8 0 R /Contents (attached) /Name /Paperclip >>",
            "<< /Type /Filespec /F (../../evil.sh) /EF << /F 12 0 R >> >>",
            "<< /Type /EmbeddedFile /Length 1 >>\nstream\nx\nendstream",
        ]), "attach.pdf")
    let cg = PDFDocument(url: withAttachments)!.documentRef!
    let listed = PTAttachments.list(cg)
    check(listed.count == 2 && Set(listed.map(\.name)) == ["note.txt", "../../evil.sh"], "找到 2 個附件（名稱樹與註解指向同一個的只算一個）：\(listed.map(\.name))")
    check(listed.first { $0.name == "note.txt" }.map { String(decoding: $0.data, as: UTF8.self) == marker } == true, "附件內容讀得對")

    func run(_ mode: PTAttachmentMode, _ input: URL) async throws -> (outputs: [URL], dir: URL) {
        let dir = work.appendingPathComponent("att-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try await PTAttachmentsSession.job(mode: mode).run([input], ToolContext(output: .folder(dir), progress: { _, _ in })), dir)
    }
    let extracted = try await run(.extract, withAttachments)
    check(extracted.outputs.count == 2, "取出 2 個檔案（實際 \(extracted.outputs.count)）")
    let dirPath = extracted.dir.resolvingSymlinksInPath().path
    check(extracted.outputs.allSatisfy { $0.resolvingSymlinksInPath().deletingLastPathComponent().path == dirPath }, "惡意的路徑檔名（../../evil.sh）被限制在輸出資料夾裡")
    check(extracted.outputs.contains { $0.lastPathComponent.hasSuffix("evil.sh") && !$0.lastPathComponent.contains("/") }, "檔名只留下 evil.sh，沒有路徑")
    check(extracted.outputs.contains { (try? String(contentsOf: $0, encoding: .utf8)) == marker }, "取出的內容和附件一致")

    // 取不出內容的附件（壓縮資料壞掉）：不能靜默消失，只有它的話也不能說成「沒有附件」
    let brokenSpec = "<< /Type /Filespec /F (broken.bin) /EF << /F 13 0 R >> >>"
    let brokenStream = "<< /Type /EmbeddedFile /Filter /FlateDecode /Length 8 >>\nstream\nNOTFLATE\nendstream"
    let mixed = writeTemp(buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (Alpha) Tj ET"],
        catalogExtra: "/Names << /EmbeddedFiles << /Names [(note.txt) 8 0 R (broken.bin) 12 0 R] >> >>",
        extraObjects: ["<< /Type /Filespec /F (note.txt) /EF << /F 9 0 R >> >>", "<< /Type /EmbeddedFile /Length 25 >>\nstream\n\(marker)\nendstream",
                       "<< >>", "<< >>", brokenSpec, brokenStream]), "attach-broken.pdf")
    let mixedList = PTAttachments.list(PDFDocument(url: mixed)!.documentRef!)
    check(mixedList.contains { $0.name == "broken.bin" && $0.skipped != nil }, "壞掉的附件列出來並標記原因（\(mixedList.map { "\($0.name):\($0.skipped ?? "ok")" })）")
    let mixedOut = try await run(.extract, mixed)
    check(mixedOut.outputs.count == 1, "正常的附件照樣取出，壞掉的略過（取出 \(mixedOut.outputs.count) 個）")
    let onlyBroken = writeTemp(buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (Alpha) Tj ET"],
        catalogExtra: "/Names << /EmbeddedFiles << /Names [(broken.bin) 8 0 R] >> >>",
        extraObjects: [brokenSpec.replacingOccurrences(of: "13 0 R", with: "9 0 R"), brokenStream]), "attach-only-broken.pdf")
    do {
        _ = try await run(.extract, onlyBroken)
        check(false, "只有壞掉的附件時應該回報取不出來")
    } catch {
        check("\(error.localizedDescription)".contains("取不出來"), "只有壞掉的附件：回報「取不出來」而不是「沒有附件」（\(error.localizedDescription)）")
    }

    let removed = try await run(.remove, withAttachments)
    if let out = removed.outputs.first, let doc = PDFDocument(url: out), let ref = doc.documentRef {
        check(PTAttachments.list(ref, withData: false).isEmpty, "移除後讀不到任何附件")
        let raw = String(decoding: (try? Data(contentsOf: out)) ?? Data(), as: UTF8.self)
        check(!raw.contains(marker) && !raw.contains("FileAttachment") && !raw.contains("evil.sh"), "附件內容、附件註解與檔名都不在輸出檔裡")
        check(doc.page(at: 0)?.string?.contains("Alpha") == true, "頁面文字還在")
        var hasDests = false
        if let catalog = ref.catalog { var names: CGPDFDictionaryRef?; var dests: CGPDFDictionaryRef?
            hasDests = CGPDFDictionaryGetDictionary(catalog, "Names", &names) && names.map { CGPDFDictionaryGetDictionary($0, "Dests", &dests) } == true }
        check(hasDests, "名稱樹裡的其他項目（命名目的地）保留")
    } else { check(false, "移除附件失敗") }

    var noAttachment = false
    do { _ = try await run(.extract, writeTemp(buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (Alpha) Tj ET"]), "no-attach.pdf")) } catch { noAttachment = true }
    check(noAttachment, "沒有附件的 PDF 會明確回報沒有附件")
    check(PTAttachments.safeName("..", index: 2) == "附件3" && PTAttachments.safeName("a\u{0}b\\c\\d<e>.txt", index: 0) == "de.txt", "檔名清理：空名字、控制字元、路徑、不合法字元")
    let longName = PTAttachments.safeName(String(repeating: "報", count: 100) + ".pdf", index: 0)
    check(longName.utf8.count <= 120 && longName.hasSuffix(".pdf"), "長檔名（中文一字三位元組）以位元組數限制並保留副檔名（\(longName.utf8.count) 位元組）")
    check(!PTAttachments.safeName("invoice\u{202E}gpj.app", index: 0).unicodeScalars.contains { $0.value == 0x202E }, "檔名裡的 Bidi 控制字元（副檔名偽裝）被濾掉")
    check(extracted.outputs.allSatisfy { getxattr($0.path, "com.apple.quarantine", nil, 0, 0, 0) > 0 }, "取出的附件有隔離標記（雙擊開啟時 Gatekeeper 會檢查）")

    // 審查補強：名稱樹互相指向不會卡死；掛在頁面 /AF 的附件也要移除；惡意修復輸入有上限
    let cyclic = writeTemp(buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (A) Tj ET"], catalogExtra: "/Names << /EmbeddedFiles 8 0 R >>",
                                    extraObjects: ["<< /Kids [8 0 R 8 0 R 8 0 R 8 0 R 8 0 R 8 0 R 8 0 R 8 0 R] >>"]), "attach-cyclic.pdf")
    let started = Date()
    check(PTAttachments.list(PDFDocument(url: cyclic)!.documentRef!).isEmpty && Date().timeIntervalSince(started) < 2, "名稱樹的 Kids 自己指向自己：立刻結束，不會指數爆量")
    let withAF = writeTemp(buildPDF(
        contents: ["BT /F1 14 Tf 72 700 Td (Alpha) Tj ET"],
        catalogExtra: "/Names << /EmbeddedFiles << /Names [(a.txt) 8 0 R] >> >>", pageExtra: "/AF [8 0 R]",
        extraObjects: ["<< /Type /Filespec /F (a.txt) /UF (a.txt) /EF << /F 9 0 R >> >>", "<< /Type /EmbeddedFile /Length 25 >>\nstream\n\(marker)\nendstream"]), "attach-af.pdf")
    let afRemoved = try await run(.remove, withAF)
    if let out = afRemoved.outputs.first {
        check(!PTAttachments.hasEmbeddedFileMarkers(out) && !String(decoding: (try? Data(contentsOf: out)) ?? Data(), as: UTF8.self).contains(marker), "頁面 /AF 上的附件也一併移除")
    } else { check(false, "移除頁面 /AF 附件失敗") }
    // 只掛在頁面 /AF、名稱樹沒有的附件：移除工具必須誠實（找不到就說沒有），不能假裝移除成功
    check(!PTAttachments.hasEmbeddedFileMarkers(writeTemp(buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (Alpha) Tj ET"]), "attach-none.pdf")), "沒有附件的檔案不會被誤判有附件痕跡（字型名稱 /EF… 不算）")
    check(PTRepair.rebuildingTrailer(Data("%PDF-1.4\n9999999 0 obj\n<< /Type /Catalog >>\nendobj\n".utf8)) == nil, "修復：物件編號遠大於物件數的惡意檔案被拒絕（避免 200 MB 的交叉參照表）")
    // 附件痕跡只看字典：壓縮串流裡偶然出現的 /EF 不能讓移除附件拒絕存檔
    let efInStream = "1 0 obj\n<< /Filter /FlateDecode /Length 10 >>\nstream\nxx/EF xxxx\nendstream\nendobj\n"
    check(PTAttachments.dictionaryText(efInStream).range(of: "/EF") == nil, "附件痕跡：串流內容裡的 /EF 不誤判")
    check(PTAttachments.dictionaryText(efInStream + "2 0 obj\n<< /EF << /F 3 0 R >> >>\nendobj\n").contains("/EF <<"), "附件痕跡：字典裡的 /EF 仍然抓到")
    check(PTAttachments.dictionaryText("<< /Length 9223372036854775807 >>\nstream\nabc").hasSuffix("stream\n"), "附件痕跡：超大 /Length 不溢位")
    check(PTAttachments.dictionaryText("<< /Length 5 0 R >>\nstream\n/EF\nendstream").contains("/EF"), "附件痕跡：不是寫入器的格式就整段掃描（保守）")
    let plain = "%PDF-1.5\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n"
    check(PTRepair.rebuildingTrailer(Data((plain + "3 0 obj\n<< /Type /ObjStm /N 1 /First 4 >>\nendobj\n").utf8)) == nil, "修復：物件包在物件串流裡就不重建（會缺頁卻看似修好）")
    check(PTRepair.rebuildingTrailer(Data((plain + "4 0 obj\n<< /Filter /Standard /V 2 /R 3 >>\nendobj\n").utf8)) == nil, "修復：加密檔案不重建（內容會是亂碼）")
    check(PTNUpGeometry.isLandscape(.booklet, orientation: .portrait, firstPageIsPortrait: true), "拼版：小冊子即使先前選過直向，仍排成橫向")
}

print("6c. 圖樣與字距：塗白不能只蓋住")
do {
    // 用圖樣上色的方塊，圖樣裡畫了字：塗白會蓋住方塊，但字留在圖樣串流裡，必須擋下
    let pattern = "BT /F1 12 Tf 0 5 Td (PATTERNSECRET) Tj ET"
    var data = buildPDF(contents: ["BT /F1 14 Tf 72 700 Td (Alpha) Tj ET /Pattern cs /P0 scn 72 600 200 40 re f"], extraObjects: [
        "<< /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 200 20] /XStep 200 /YStep 20 /Resources << /Font << /F1 3 0 R >> >> /Length \(pattern.utf8.count) >>\nstream\n\(pattern)\nendstream",
        "<< /Font << /F1 3 0 R >> /Pattern << /P0 8 0 R >> >>",
    ])
    // 換成有圖樣的資源（同長度替換，交叉參照表的位移不變）
    data = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "/Resources 4 0 R", with: "/Resources 9 0 R").utf8)
    let src = writeTemp(data, "pattern-text.pdf")
    let d = PDFDocument(url: src)!
    let s = try PTTextScanner.scan(d.documentRef!.page(at: 1)!)
    check(s.opaque.contains { $0.reason.contains("圖樣") }, "圖樣裡有字時標成無法編輯")
    let w = PTTextEdit(page: 0, kind: .whiteout, rect: CGRect(x: 70, y: 598, width: 204, height: 44))
    let out = work.appendingPathComponent("pattern-text-out.pdf")
    check(!tryApply([w], to: src, output: out) || !fileContains("PATTERNSECRET", out), "塗白圖樣方塊：拒絕存檔，或圖樣裡的字已不在檔案裡")

    // 沒有字寬資料的字型（無法定位）配上大字距：無法編輯的範圍要涵蓋字距推出去的部分
    let spaced = writeTemp(buildPDF(contents: ["BT /F9 10 Tf 30 Tc 72 500 Td (ABCDEFGH) Tj ET"]), "tc-spacing.pdf")
    let ds = PDFDocument(url: spaced)!
    let ss = try PTTextScanner.scan(ds.documentRef!.page(at: 1)!)
    // 8 個字、每字 30pt 字距，最後一個字大約在 x = 72 + 7 * (30 + 10) = 352
    check(ss.opaque.contains { $0.bounds.maxX >= 352 }, "大字距的無法定位文字，範圍涵蓋到最後一個字")

    // 圖片：塗白不能只蓋住。完全蓋住的整張刪除（內容與資源），只蓋到一部分的拒絕存檔
    func imagePDF(_ content: String, _ name: String) -> URL {
        var d = buildPDF(contents: [content], extraObjects: [
            "<< /Type /XObject /Subtype /Image /Width 2 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 8 /Length 4 >>\nstream\nIMGX\nendstream",
            "<< /Font << /F1 3 0 R >> /XObject << /Im1 8 0 R >> >>",
        ])
        d = Data(String(decoding: d, as: UTF8.self).replacingOccurrences(of: "/Resources 4 0 R", with: "/Resources 9 0 R").utf8)
        return writeTemp(d, name)
    }
    func pageXObjects(_ url: URL) -> [String] {
        guard let pdf = CGPDFDocument(url as CFURL), let page = pdf.page(at: 1), let dict = page.dictionary else { return ["?"] }
        var res: CGPDFDictionaryRef?, xo: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dict, "Resources", &res), let res, CGPDFDictionaryGetDictionary(res, "XObject", &xo), let xo else { return [] }
        var names: [String] = []
        CGPDFDictionaryApplyBlock(xo, { key, _, _ in names.append(String(cString: key)); return true }, nil)
        return withExtendedLifetime(pdf) { names }
    }
    func imagesLeft(_ url: URL) -> Int { (try? PTTextScanner.scan(CGPDFDocument(url as CFURL)!.page(at: 1)!).images.count) ?? -1 }
    let covering = CGRect(x: 70, y: 598, width: 104, height: 104)   // 圖片在 (72,600) 100×100

    let imgIn = imagePDF("BT /F1 14 Tf 72 750 Td (Alpha) Tj ET q 100 0 0 100 72 600 cm /Im1 Do Q", "image.pdf")
    let imgOut = work.appendingPathComponent("image-out.pdf")
    check(tryApply([PTTextEdit(page: 0, kind: .whiteout, rect: covering)], to: imgIn, output: imgOut), "塗白完全蓋住圖片：可以儲存")
    check(imagesLeft(imgOut) == 0 && !pageXObjects(imgOut).contains("Im1"), "圖片從內容與資源中都刪除（剩下 \(imagesLeft(imgOut)) 張、資源 \(pageXObjects(imgOut))）")
    check(PDFDocument(url: imgOut)?.page(at: 0)?.string?.contains("Alpha") == true, "圖片外的文字還在")

    var partialRefused = false
    do { try PTEditor.apply([PTTextEdit(page: 0, kind: .whiteout, rect: CGRect(x: 70, y: 598, width: 50, height: 50))], to: imgIn, output: work.appendingPathComponent("image-partial.pdf")) }
    catch { partialRefused = "\(error.localizedDescription)".contains("一部分") }
    check(partialRefused, "塗白只蓋到圖片的一部分：拒絕存檔並說明原因")

    let inline = imagePDF("BT /F1 14 Tf 72 750 Td (Alpha) Tj ET q 100 0 0 100 72 600 cm BI /W 2 /H 2 /CS /G /BPC 8 ID IMGX EI Q", "inline-image.pdf")
    let inlineOut = work.appendingPathComponent("inline-image-out.pdf")
    check(tryApply([PTTextEdit(page: 0, kind: .whiteout, rect: covering)], to: inline, output: inlineOut) && imagesLeft(inlineOut) == 0, "內嵌圖片完全蓋住：整張刪除")

    let alt = imagePDF("BT /F1 14 Tf 72 750 Td (Alpha) Tj ET /Figure << /Alt (ALTSECRET) >> BDC q 100 0 0 100 72 600 cm /Im1 Do Q EMC", "image-alt.pdf")
    let altOut = work.appendingPathComponent("image-alt-out.pdf")
    check(tryApply([PTTextEdit(page: 0, kind: .whiteout, rect: covering)], to: alt, output: altOut) && !fileContains("ALTSECRET", altOut), "刪除的圖片的替代文字（Alt）一併移除")

    let twice = imagePDF("q 100 0 0 100 72 600 cm /Im1 Do Q q 50 0 0 50 300 300 cm /Im1 Do Q", "image-twice.pdf")
    let twiceOut = work.appendingPathComponent("image-twice-out.pdf")
    check(tryApply([PTTextEdit(page: 0, kind: .whiteout, rect: covering)], to: twice, output: twiceOut) && imagesLeft(twiceOut) == 1 && pageXObjects(twiceOut).contains("Im1"),
          "同一張圖在別處還有畫：只刪被蓋住的那次，資源保留")

    // 圖片資料不能透過其他路徑留在檔案裡：圖樣、沒有資源的舊式表單、多頁共用的資源字典
    func rawPDF(_ objects: [String]) -> Data {
        var out = Data("%PDF-1.7\n".utf8), offsets: [Int] = []
        for (i, o) in objects.enumerated() { offsets.append(out.count); out.append(Data("\(i + 1) 0 obj\n\(o)\nendobj\n".utf8)) }
        let xref = out.count
        var t = "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n" + offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
        t += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        out.append(Data(t.utf8))
        return out
    }
    func stream(_ dict: String, _ s: String) -> String { "<< \(dict) /Length \(s.utf8.count) >>\nstream\n\(s)\nendstream" }
    let secretImage = stream("/Type /XObject /Subtype /Image /Width 9 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8", "SECRETIMG")
    let otherImage = stream("/Type /XObject /Subtype /Image /Width 9 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8", "OTHERIMG0")
    let box = CGRect(x: 90, y: 490, width: 220, height: 120)   // 圖片在 (100,500) 200×100
    /// 存檔後的檔案裡還找不找得到這份圖片資料（不管有沒有畫出來）
    func imageDataLeft(_ url: URL, _ data: String) -> Bool {
        guard let pdf = CGPDFDocument(url as CFURL) else { return true }
        return withExtendedLifetime(pdf) { PTTextScanner.reachableImages(pdf).values.contains(Data(data.utf8)) }
    }
    func whiteoutSafe(_ name: String, _ objects: [String]) -> (saved: Bool, leaked: Bool, out: URL) {
        let src = writeTemp(rawPDF(objects), "\(name).pdf"), out = work.appendingPathComponent("\(name)-out.pdf")
        let saved = tryApply([PTTextEdit(page: 0, kind: .whiteout, rect: box)], to: src, output: out)
        return (saved, saved && imageDataLeft(out, "SECRETIMG"), out)
    }
    let catalog = "<< /Type /Catalog /Pages 2 0 R >>"
    let viaPattern = whiteoutSafe("image-pattern", [catalog, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 4 0 R /Resources << /Pattern << /P0 5 0 R >> >> >>",
        stream("", "/Pattern cs /P0 scn 100 500 200 100 re f"),
        stream("/PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 200 100] /XStep 200 /YStep 100 /Matrix [1 0 0 1 100 500] /Resources << /XObject << /Im1 6 0 R >> >>", "q 200 0 0 100 0 0 cm /Im1 Do Q"),
        secretImage])
    check(!viaPattern.leaked, "圖樣裡的圖片：拒絕存檔或圖片資料不在檔案裡（存檔：\(viaPattern.saved)）")
    let legacy = whiteoutSafe("image-legacy-form", [catalog, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 4 0 R /Resources << /XObject << /Fm1 5 0 R /Im1 6 0 R >> >> >>",
        stream("", "/Fm1 Do"),
        stream("/Type /XObject /Subtype /Form /BBox [100 500 300 600]", "q 200 0 0 100 100 500 cm /Im1 Do Q"),
        secretImage])
    check(!legacy.leaked, "沒有資源的舊式表單沿用頁面的圖片：拒絕存檔或圖片資料不在檔案裡（存檔：\(legacy.saved)）")
    let shared = whiteoutSafe("image-shared", [catalog,
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /Resources << /XObject << /Im1 7 0 R /Im2 8 0 R >> >> >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 5 0 R >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 6 0 R >>",
        stream("", "q 200 0 0 100 100 500 cm /Im1 Do Q"), stream("", "q 200 0 0 100 100 500 cm /Im2 Do Q"),
        secretImage, otherImage])
    check(shared.saved && !shared.leaked, "多頁共用資源：第 1 頁塗白的圖片資料從整個檔案移除（存檔：\(shared.saved)）")
    check(shared.saved && imageDataLeft(shared.out, "OTHERIMG0") && (try? PTTextScanner.scan(CGPDFDocument(shared.out as CFURL)!.page(at: 2)!).images.count) == 1,
          "多頁共用資源：第 2 頁自己的圖片不受影響")
    // 兩頁都畫同一張圖，只塗白第 1 頁：第 2 頁還看得到，資料必須保留（不能誤刪別頁的內容）
    let sharedBoth = whiteoutSafe("image-shared-both", [catalog,
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /Resources << /XObject << /Im1 7 0 R >> >> >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 5 0 R >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 6 0 R >>",
        stream("", "q 200 0 0 100 100 500 cm /Im1 Do Q"), stream("", "q 200 0 0 100 100 500 cm /Im1 Do Q"),
        secretImage])
    check(sharedBoth.saved && (try? PTTextScanner.scan(CGPDFDocument(sharedBoth.out as CFURL)!.page(at: 2)!).images.count) == 1,
          "兩頁共用同一張圖、只塗白第 1 頁：第 2 頁的圖還在")

    // 6 層圖樣、每層引用下一層 64 次：沒有快取的話要展開 64^5 次（約 30 分鐘），掃描必須立刻完成
    let k = 64, levels = 6
    var objs = ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Resources << /Pattern << /P0 5 0 R >> >> /Contents 4 0 R >>",
                "<< /Length 30 >>\nstream\n/Pattern cs /P0 scn 0 0 9 9 re f\nendstream"]
    for l in 0..<levels {
        let body = l == levels - 1 ? "0 0 9 9 re f\n" : String(repeating: "/P0 scn\n", count: k)
        let res = l == levels - 1 ? "<< >>" : "<< /Pattern << /P0 \(6 + l) 0 R >> >>"
        objs.append("<< /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 9 9] /XStep 9 /YStep 9 /Resources \(res) /Length \(body.utf8.count) >>\nstream\n\(body)endstream")
    }
    var pdf = "%PDF-1.4\n", offs: [Int] = []
    for (i, o) in objs.enumerated() { offs.append(pdf.utf8.count); pdf += "\(i + 1) 0 obj\n\(o)\nendobj\n" }
    let xref = pdf.utf8.count
    pdf += "xref\n0 \(objs.count + 1)\n0000000000 65535 f \n" + offs.map { String(format: "%010d 00000 n \n", $0) }.joined()
    pdf += "trailer\n<< /Size \(objs.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
    let bomb = CGPDFDocument(CGDataProvider(data: Data(pdf.utf8) as CFData)!)!
    let started = Date()
    _ = try PTTextScanner.scan(bomb.page(at: 1)!)
    let elapsed = Date().timeIntervalSince(started)
    check(elapsed < 2, "層層重複引用的圖樣不會讓掃描卡住（\(String(format: "%.3f", elapsed)) 秒）")
}

// MARK: 7. 額外的 PDF

for path in CommandLine.arguments.dropFirst() {
    let url = URL(fileURLWithPath: path)
    print("7. \(url.lastPathComponent)")
    guard let d = PDFDocument(url: url), let p = d.page(at: 0), let cgPage = d.documentRef?.page(at: 1) else { check(false, "無法開啟"); continue }
    let s = try PTTextScanner.scan(cgPage)
    let segs = s.segments()
    print("    分段：" + segs.prefix(30).map { (p.selection(for: $0.rect)?.string ?? "").replacingOccurrences(of: "\n", with: "⏎") }.joined(separator: " ｜ "))
    check(s.opaque.isEmpty, "所有文字都能定位（無法編輯：\(s.opaque.map(\.reason))）")
    if let seg = segs.first(where: { (p.selection(for: $0.rect)?.string ?? "").count >= 2 }) {
        let original = p.selection(for: seg.rect)?.string ?? ""
        let out = work.appendingPathComponent("extra-\(url.lastPathComponent)")
        do {
            try PTEditor.apply([replaceEdit(seg, original: original, with: "EDITED")], to: url, output: out)
            let t = PDFDocument(url: out)!.page(at: 0)!.string ?? ""
            check(t.contains("EDITED"), "改「\(original)」→ EDITED 成功")
        } catch {
            check(false, "改「\(original)」失敗：\(error)")
        }
    }
}

print(failures == 0 ? "\n全部通過" : "\n\(failures) 項失敗")
exit(failures == 0 ? 0 : 1)
