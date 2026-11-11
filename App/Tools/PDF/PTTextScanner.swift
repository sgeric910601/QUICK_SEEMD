import CoreGraphics
import CoreText
import Foundation

// 依內容串流算出每個字在頁面上的位置（頁面座標＝PDF 使用者空間），供「編輯 PDF」選取文字與刪除原文字。
// 只信任能精確算出字寬的字型；算不出來的文字標成「無法編輯」，不會猜測位置後去刪除。

/// 一個字（字碼）在頁面上的位置。
struct PTGlyph {
    /// 所屬指令在內容串流中的索引
    let op: Int
    /// 在該指令所有字碼中的序號
    let index: Int
    /// 字的外框（頁面座標）
    let box: CGRect
    /// 基線起點（頁面座標）
    let origin: CGPoint
    /// 實際字級（已套用所有縮放）
    let size: CGFloat
    let font: PTFontInfo
    let fill: PTColor
    /// 文字方向是水平、未旋轉
    let upright: Bool
    /// 不可見文字（例如 OCR 文字層）
    let invisible: Bool
    /// 字碼與位元組長度（改寫時重組字串用）
    let code: Int
    let length: Int
    /// 刪掉這個字時，要補上的 TJ 位移（讓後面的字留在原位）
    let advance: Double
}

struct PTColor: Equatable, Sendable {
    var r: CGFloat, g: CGFloat, b: CGFloat
    static let black = PTColor(r: 0, g: 0, b: 0)
    var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: 1) }
}

/// 無法精確定位的文字（字型不支援、在表單物件內…）：只知道大概範圍。
struct PTOpaqueText {
    let op: Int
    let bounds: CGRect
    let reason: String
}

/// 一段可以編輯的文字：同一條基線、字距連續的一串字。
struct PTTextSegment: Identifiable {
    let id: Int
    let glyphs: [PTGlyph]
    let rect: CGRect
    var origin: CGPoint { glyphs.first?.origin ?? rect.origin }
    var size: CGFloat { glyphs.map(\.size).max() ?? 12 }
    var font: PTFontInfo? { glyphs.first?.font }
    var fill: PTColor { glyphs.first?.fill ?? .black }
    var editable: Bool { glyphs.allSatisfy(\.upright) }
    var keys: Set<PTGlyphKey> { Set(glyphs.map { PTGlyphKey(op: $0.op, index: $0.index) }) }
}

struct PTGlyphKey: Hashable, Sendable {
    let op: Int
    let index: Int
}

/// 一頁的掃描結果。
struct PTPageScan {
    let operations: [PTContentOperation]
    let content: Data
    let glyphs: [PTGlyph]
    let opaque: [PTOpaqueText]
    /// 含 ActualText／Alt 等替代文字的標記內容：BDC 指令索引 → 範圍內的指令索引
    let markedSpans: [(bdc: Int, ops: Range<Int>)]
    /// BMC／BDC 與 EMC 成對。不成對時替代文字（ActualText）的範圍算不準，修改這一頁可能讓舊字殘留在屬性裡。
    var markedBalanced = true
    /// 直線（表格框線、儲存格邊緣）：x 位置與上下範圍
    var rules: [(x: CGFloat, y0: CGFloat, y1: CGFloat)] = []
    /// 表格框線（頁面座標）：垂直線 x＋y 範圍、水平線 y＋x 範圍。包含細長的填色矩形與描邊矩形的邊。
    var gridV: [(x: CGFloat, y0: CGFloat, y1: CGFloat)] = []
    var gridH: [(y: CGFloat, x0: CGFloat, x1: CGFloat)] = []
    /// 畫圖片的指令（圖片 XObject、內嵌圖片、含圖片的表單物件）與在頁面上的範圍。name 是 XObject 資源名稱，內嵌圖片為 nil。
    /// 塗白不能只蓋住圖片：完全蓋住的整張刪除，只蓋到一部分的拒絕存檔。
    var images: [(op: Int, name: String?, bounds: CGRect)] = []

    /// 兩個字之間有直線隔開（不同的儲存格）。
    private func separated(_ a: PTGlyph, _ b: PTGlyph) -> Bool {
        let lo = min(a.box.maxX, b.box.minX) - a.size * 0.15
        let hi = max(a.box.maxX, b.box.minX) + b.size * 0.15
        let y = a.origin.y + a.size * 0.3
        return rules.contains { $0.x > lo && $0.x < hi && $0.y0 - 1 <= y && y <= $0.y1 + 1 }
    }

    func segments() -> [PTTextSegment] {
        var result: [PTTextSegment] = []
        var current: [PTGlyph] = []
        func close() {
            let visible = current.filter { !$0.invisible }
            if !visible.isEmpty {
                let rect = visible.dropFirst().reduce(visible[0].box) { $0.union($1.box) }
                result.append(PTTextSegment(id: result.count, glyphs: visible, rect: rect))
            }
            current.removeAll()
        }
        for g in glyphs where !g.invisible {
            if let last = current.last {
                let sameLine = abs(g.origin.y - last.origin.y) < max(last.size, g.size) * 0.3
                let gap = g.box.minX - last.box.maxX
                let em = max(last.size, g.size)
                // 間隔超過約一個字寬（表格的欄、對齊用的大空白）就切成不同段
                if !sameLine || gap > em * 0.9 || gap < -em * 0.6 || g.upright != last.upright || separated(last, g) {
                    close()
                }
            }
            current.append(g)
        }
        close()
        return result
    }
}

// MARK: - 數值

/// 來自檔案的數字轉成整數：非有限值或超出範圍時夾住，不會讓程式中止。
func ptInt(_ v: Double, _ range: ClosedRange<Int> = -1_000_000_000...1_000_000_000) -> Int {
    guard v.isFinite else { return 0 }
    return Int(min(max(v, Double(range.lowerBound)), Double(range.upperBound)))
}

/// CID 與字碼的合理範圍
private let ptCodeRange = 0...0xFFFF_FFFF

// MARK: - 字型

final class PTFontInfo {
    enum Kind {
        /// 單位元組字型：字碼 → 字寬（1/1000 字級）
        case simple(widths: [Int: Double], missing: Double)
        /// 複合字型：依 codespace 切字碼，字碼 → CID → 字寬
        case composite(codespace: [PTCodespaceRange], cid: PTCIDMap, widths: [Int: Double], defaultWidth: Double)
        case unsupported(String)
    }

    let kind: Kind
    /// 去掉子集前綴（ABCDEF+）的字型名稱
    let baseName: String
    let bold: Bool
    let italic: Bool
    let serif: Bool

    init(kind: Kind, baseName: String, bold: Bool, italic: Bool, serif: Bool) {
        self.kind = kind
        self.baseName = baseName
        self.bold = bold
        self.italic = italic
        self.serif = serif
    }

    var isSupported: Bool { if case .unsupported = kind { return false } else { return true } }

    /// 把字串切成字碼（含每個字碼的位元組長度）。
    func codes(in data: Data) -> [(code: Int, length: Int)] {
        let bytes = [UInt8](data)
        switch kind {
        case .simple, .unsupported:
            return bytes.map { (Int($0), 1) }
        case .composite(let ranges, _, _, _):
            var out: [(Int, Int)] = []
            var i = 0
            while i < bytes.count {
                var matched = false
                for n in 1...4 where i + n <= bytes.count {
                    var v = 0
                    for k in 0..<n { v = v << 8 | Int(bytes[i + k]) }
                    if ranges.contains(where: { $0.length == n && $0.low <= v && v <= $0.high }) {
                        out.append((v, n))
                        i += n
                        matched = true
                        break
                    }
                }
                if !matched {
                    // 不在任何範圍：依規格取最短可能長度
                    // 結尾不足 n 個位元組時，只回報實際讀到的長度（改寫時才不會多補位元組）
                    let n = min(ranges.map(\.length).min() ?? 1, bytes.count - i)
                    var v = 0
                    for k in 0..<n { v = v << 8 | Int(bytes[i + k]) }
                    out.append((v, n))
                    i += n
                }
            }
            return out
        }
    }

    /// 字寬（1/1000 字級）；不支援的字型回傳 nil。
    func width(_ code: Int) -> Double? {
        switch kind {
        case .simple(let widths, let missing):
            return widths[code] ?? missing
        case .composite(_, let cid, let widths, let dw):
            let c = cid.cid(for: code)
            return widths[c] ?? dw
        case .unsupported:
            return nil
        }
    }
}

struct PTCodespaceRange {
    let length: Int
    let low: Int
    let high: Int
}

struct PTCIDMap {
    /// nil 代表 Identity（CID＝字碼）
    var ranges: [(low: Int, high: Int, cid: Int)]?

    func cid(for code: Int) -> Int {
        guard let ranges else { return code }
        for r in ranges where r.low <= code && code <= r.high {
            let (v, overflow) = r.cid.addingReportingOverflow(code - r.low)
            return overflow ? 0 : v
        }
        return 0
    }
}

enum PTFontLoader {
    static func load(_ font: CGPDFDictionaryRef) -> PTFontInfo {
        let subtype = name(font, "Subtype") ?? ""
        var base = name(font, "BaseFont") ?? ""
        if base.count > 7, base.dropFirst(6).first == "+", base.prefix(6).allSatisfy({ $0.isUppercase }) {
            base = String(base.dropFirst(7))
        }
        var descriptor: CGPDFDictionaryRef?
        var descendant: CGPDFDictionaryRef?
        if subtype == "Type0" {
            var arr: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(font, "DescendantFonts", &arr), let arr, CGPDFArrayGetCount(arr) > 0 {
                var d: CGPDFDictionaryRef?
                if CGPDFArrayGetDictionary(arr, 0, &d) { descendant = d }
            }
            if let descendant { CGPDFDictionaryGetDictionary(descendant, "FontDescriptor", &descriptor) }
        } else {
            CGPDFDictionaryGetDictionary(font, "FontDescriptor", &descriptor)
        }
        let style = styleFlags(base: base, descriptor: descriptor)
        func make(_ kind: PTFontInfo.Kind) -> PTFontInfo {
            PTFontInfo(kind: kind, baseName: base, bold: style.bold, italic: style.italic, serif: style.serif)
        }

        switch subtype {
        case "Type1", "MMType1", "TrueType":
            var widths: [Int: Double] = [:]
            var first: CGPDFInteger = 0
            var arr: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(font, "Widths", &arr), let arr, CGPDFDictionaryGetInteger(font, "FirstChar", &first) {
                guard (0...255).contains(first) else { return make(.unsupported("字型資料不正確")) }
                for i in 0..<min(CGPDFArrayGetCount(arr), 256) {
                    var w: CGPDFReal = 0
                    if CGPDFArrayGetNumber(arr, i, &w) { widths[Int(first) + i] = Double(w) }
                }
            } else if let standard = standardWidths(base) {
                widths = standard
            } else {
                return make(.unsupported("字型沒有字寬資料"))
            }
            var missing: CGPDFReal = 0
            if let descriptor { CGPDFDictionaryGetNumber(descriptor, "MissingWidth", &missing) }
            return make(.simple(widths: widths, missing: Double(missing)))
        case "Type0":
            guard let descendant else { return make(.unsupported("複合字型缺少子字型")) }
            guard let encoding = cmap(font) else { return make(.unsupported("這種字型編碼暫不支援")) }
            if encoding.vertical { return make(.unsupported("直排文字暫不支援")) }
            var dw: CGPDFReal = 1000
            CGPDFDictionaryGetNumber(descendant, "DW", &dw)
            guard let widths = cidWidths(descendant) else { return make(.unsupported("字型資料過大或不正確")) }
            return make(.composite(codespace: encoding.codespace, cid: encoding.cid, widths: widths, defaultWidth: Double(dw)))
        case "Type3":
            return make(.unsupported("Type 3 字型暫不支援"))
        default:
            return make(.unsupported("未知的字型類型"))
        }
    }

    private static func name(_ d: CGPDFDictionaryRef, _ key: String) -> String? {
        var p: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(d, key, &p), let p else { return nil }
        return String(cString: p)
    }

    private static func styleFlags(base: String, descriptor: CGPDFDictionaryRef?) -> (bold: Bool, italic: Bool, serif: Bool) {
        let lower = base.lowercased()
        var bold = ["bold", "black", "heavy", "semibold", "demi", "w6", "w7", "w8", "w9"].contains { lower.contains($0) }
        var italic = lower.contains("italic") || lower.contains("oblique")
        var serif = ["times", "serif", "ming", "song", "mincho", "georgia", "garamond", "cambria", "kai", "明", "宋"].contains { lower.contains($0) }
            && !lower.contains("sans")
        if let descriptor {
            var flags: CGPDFInteger = 0
            if CGPDFDictionaryGetInteger(descriptor, "Flags", &flags) {
                if flags & (1 << 18) != 0 { bold = true }
                if flags & (1 << 6) != 0 { italic = true }
                if flags & (1 << 1) != 0 { serif = true }
            }
            var weight: CGPDFReal = 0
            if CGPDFDictionaryGetNumber(descriptor, "FontWeight", &weight), weight >= 600 { bold = true }
        }
        return (bold, italic, serif)
    }

    /// 複合字型的編碼：Identity／UCS2 這類固定 2 位元組，或內嵌 CMap。
    private static func cmap(_ font: CGPDFDictionaryRef) -> (codespace: [PTCodespaceRange], cid: PTCIDMap, vertical: Bool)? {
        let twoByte = [PTCodespaceRange(length: 2, low: 0, high: 0xFFFF)]
        if let n = name(font, "Encoding") {
            if n == "Identity-H" { return (twoByte, PTCIDMap(ranges: nil), false) }
            if n == "Identity-V" { return (twoByte, PTCIDMap(ranges: nil), true) }
            return nil  // 其他預設 CMap（例如 ETen-B5-H）需要外部對照表
        }
        var stream: CGPDFStreamRef?
        guard CGPDFDictionaryGetStream(font, "Encoding", &stream), let stream else { return nil }
        var format = CGPDFDataFormat.raw
        guard let data = CGPDFStreamCopyData(stream, &format), format == .raw else { return nil }
        var vertical = false
        if let dict = CGPDFStreamGetDictionary(stream) {
            var wmode: CGPDFInteger = 0
            if CGPDFDictionaryGetInteger(dict, "WMode", &wmode) { vertical = wmode == 1 }
            if let parent = name(dict, "UseCMap"), parent != "Identity-H" { return nil }
        }
        guard let parsed = parseCMap(data as Data) else { return nil }
        return (parsed.codespace, parsed.cid, vertical)
    }

    /// 內嵌 CMap：讀 codespacerange、cidrange、cidchar。
    static func parseCMap(_ data: Data) -> (codespace: [PTCodespaceRange], cid: PTCIDMap)? {
        guard let ops = try? PTContentParser.parse(data) else { return nil }
        var codespace: [PTCodespaceRange] = []
        var ranges: [(Int, Int, Int)] = []
        var pending: [PTOperand] = []
        var section = ""
        for op in ops {
            switch op.op {
            case "begincodespacerange", "begincidrange", "begincidchar":
                section = op.op
                pending = []
            case "endcodespacerange", "endcidrange", "endcidchar":
                pending += op.operands
                switch section {
                case "begincodespacerange":
                    var i = 0
                    while i + 1 < pending.count {
                        if let lo = pending[i].string, let hi = pending[i + 1].string, lo.count == hi.count, (1...4).contains(lo.count) {
                            codespace.append(PTCodespaceRange(length: lo.count, low: int(lo), high: int(hi)))
                        }
                        i += 2
                    }
                case "begincidrange":
                    var i = 0
                    while i + 2 < pending.count {
                        if let lo = pending[i].string, let hi = pending[i + 1].string, let c = pending[i + 2].number {
                            ranges.append((int(lo), int(hi), ptInt(c, ptCodeRange)))
                        }
                        i += 3
                    }
                case "begincidchar":
                    var i = 0
                    while i + 1 < pending.count {
                        if let code = pending[i].string, let c = pending[i + 1].number { ranges.append((int(code), int(code), ptInt(c, ptCodeRange))) }
                        i += 2
                    }
                default:
                    break
                }
                section = ""
                pending = []
            default:
                if !section.isEmpty { pending += op.operands }
            }
        }
        guard !codespace.isEmpty else { return nil }
        return (codespace, PTCIDMap(ranges: ranges.map { (low: $0.0, high: $0.1, cid: $0.2) }))
    }

    /// 位元組轉整數（最多 4 位元組，避免溢位）。
    private static func int(_ data: Data) -> Int { data.prefix(4).reduce(0) { $0 << 8 | Int($1) } }

    /// 子字型的 W 陣列：「c [w1 w2 …]」或「c1 c2 w」。CID 最多 65536 個；總筆數超過上限（惡意檔案）時回傳 nil。
    private static func cidWidths(_ d: CGPDFDictionaryRef) -> [Int: Double]? {
        var out: [Int: Double] = [:]
        var budget = 300_000
        var arr: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(d, "W", &arr), let arr else { return out }
        let count = CGPDFArrayGetCount(arr)
        var i = 0
        while i < count {
            var first: CGPDFReal = 0
            guard CGPDFArrayGetNumber(arr, i, &first) else { break }
            var list: CGPDFArrayRef?
            if i + 1 < count, CGPDFArrayGetArray(arr, i + 1, &list), let list {
                let start = ptInt(first, 0...0xFFFF)
                let n = min(CGPDFArrayGetCount(list), 0x10000 - start)
                budget -= n
                guard budget >= 0 else { return nil }
                for k in 0..<n {
                    var w: CGPDFReal = 0
                    if CGPDFArrayGetNumber(list, k, &w) { out[start + k] = Double(w) }
                }
                i += 2
            } else if i + 2 < count {
                var last: CGPDFReal = 0, w: CGPDFReal = 0
                guard CGPDFArrayGetNumber(arr, i + 1, &last), CGPDFArrayGetNumber(arr, i + 2, &w) else { break }
                let lo = ptInt(first, 0...0xFFFF), hi = ptInt(last, 0...0xFFFF)
                if lo <= hi {
                    budget -= hi - lo + 1
                    guard budget >= 0 else { return nil }
                    for c in lo...hi { out[c] = Double(w) }
                }
                i += 3
            } else {
                break
            }
        }
        return out
    }

    /// 標準 14 字型（沒有 Widths 時）：用系統同名字型量 Latin-1 字寬。
    private static func standardWidths(_ base: String) -> [Int: Double]? {
        let map = ["Helvetica": "Helvetica", "Helvetica-Bold": "Helvetica-Bold", "Helvetica-Oblique": "Helvetica-Oblique",
                   "Helvetica-BoldOblique": "Helvetica-BoldOblique", "Times-Roman": "Times-Roman", "Times-Bold": "Times-Bold",
                   "Times-Italic": "Times-Italic", "Times-BoldItalic": "Times-BoldItalic", "Courier": "Courier",
                   "Courier-Bold": "Courier-Bold", "Courier-Oblique": "Courier-Oblique", "Courier-BoldOblique": "Courier-BoldOblique",
                   "Arial": "ArialMT", "Arial,Bold": "Arial-BoldMT", "TimesNewRoman": "TimesNewRomanPSMT"]
        guard let ps = map[base] else { return nil }
        let font = CTFontCreateWithName(ps as CFString, 1000, nil)
        var out: [Int: Double] = [:]
        for code in 32...255 {
            guard let scalar = UnicodeScalar(code) else { continue }
            var ch = UniChar(scalar.value)
            var glyph: CGGlyph = 0
            guard CTFontGetGlyphsForCharacters(font, &ch, &glyph, 1) else { continue }
            var advance = CGSize.zero
            CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &advance, 1)
            out[code] = Double(advance.width)
        }
        return out
    }
}

// MARK: - 掃描

enum PTTextScanner {
    struct GraphicsState {
        var ctm = CGAffineTransform.identity
        var fill = PTColor.black
        var fillComponents = 1
        var charSpacing: Double = 0
        var wordSpacing: Double = 0
        var scale: Double = 1
        var leading: Double = 0
        var fontName: String?
        var fontSize: Double = 0
        var rise: Double = 0
        var render = 0
    }

    /// 讀一頁的內容（多個串流依序接起來）。
    static func content(of page: CGPDFPage) -> Data? {
        guard let dict = page.dictionary else { return nil }
        var object: CGPDFObjectRef?
        guard CGPDFDictionaryGetObject(dict, "Contents", &object), let object else { return Data() }
        var streams: [CGPDFStreamRef] = []
        var stream: CGPDFStreamRef?
        var array: CGPDFArrayRef?
        if CGPDFObjectGetValue(object, .stream, &stream), let stream {
            streams = [stream]
        } else if CGPDFObjectGetValue(object, .array, &array), let array {
            for i in 0..<CGPDFArrayGetCount(array) {
                var s: CGPDFStreamRef?
                if CGPDFArrayGetStream(array, i, &s), let s { streams.append(s) }
            }
        }
        var data = Data()
        for s in streams {
            var format = CGPDFDataFormat.raw
            guard let d = CGPDFStreamCopyData(s, &format), format == .raw else { return nil }
            data.append(d as Data)
            data.append(0x0A)
        }
        return data
    }

    static func scan(_ page: CGPDFPage) throws -> PTPageScan {
        guard let data = content(of: page) else { throw PTContentError.malformed("無法讀取頁面內容") }
        let ops = try PTContentParser.parse(data)
        let resources = inheritedResources(page)
        let textCache = StreamTextCache()
        var fontCache: [String: PTFontInfo] = [:]
        func font(_ name: String) -> PTFontInfo? {
            if let f = fontCache[name] { return f }
            guard let resources else { return nil }
            var fonts: CGPDFDictionaryRef?
            var f: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(resources, "Font", &fonts), let fonts,
                  CGPDFDictionaryGetDictionary(fonts, name, &f), let f else { return nil }
            let info = PTFontLoader.load(f)
            fontCache[name] = info
            return info
        }

        var gs = GraphicsState()
        var stack: [GraphicsState] = []
        var tm = CGAffineTransform.identity
        var tlm = CGAffineTransform.identity
        // 前面有算不出字寬的文字時，目前位置不可信，直到下一次明確設定位置
        var lost = false
        var glyphs: [PTGlyph] = []
        var opaque: [PTOpaqueText] = []
        var images: [(op: Int, name: String?, bounds: CGRect)] = []
        var marked: [(bdc: Int, hasAlt: Bool)] = []
        var spans: [(bdc: Int, ops: Range<Int>)] = []
        var balanced = true
        // 路徑：用來找表格的直線
        var rules: [(x: CGFloat, y0: CGFloat, y1: CGFloat)] = []
        var gridV: [(x: CGFloat, y0: CGFloat, y1: CGFloat)] = []
        var gridH: [(y: CGFloat, x0: CGFloat, x1: CGFloat)] = []
        var lines: [(CGPoint, CGPoint)] = []
        var rects: [CGRect] = []
        var current: CGPoint?
        var start: CGPoint?
        func paint(stroke: Bool) {
            // 表格框線有上限：達到就不再收集（用 removeFirst 在大量矩形時是 O(n²)）
            func addV(_ x: CGFloat, _ y0: CGFloat, _ y1: CGFloat) { if gridV.count < 20_000 { gridV.append((x, y0, y1)) } }
            func addH(_ y: CGFloat, _ x0: CGFloat, _ x1: CGFloat) { if gridH.count < 20_000 { gridH.append((y, x0, x1)) } }
            for (a, b) in lines where abs(a.x - b.x) < 0.5 && abs(a.y - b.y) > 3 {
                rules.append((a.x, min(a.y, b.y), max(a.y, b.y)))
                addV(a.x, min(a.y, b.y), max(a.y, b.y))
            }
            for (a, b) in lines where abs(a.y - b.y) < 0.5 && abs(a.x - b.x) > 3 {
                addH(a.y, min(a.x, b.x), max(a.x, b.x))
            }
            // 表格框線：細長的填色矩形（瀏覽器畫邊框的方式）與描邊矩形的四條邊；大面積的填色是底色，不算框線
            for r in rects {
                if r.width <= 3 && r.height > 3 { addV(r.midX, r.minY, r.maxY) }
                else if r.height <= 3 && r.width > 3 { addH(r.midY, r.minX, r.maxX) }
                else if stroke && r.width > 3 && r.height > 3 {
                    addV(r.minX, r.minY, r.maxY); addV(r.maxX, r.minY, r.maxY)
                    addH(r.minY, r.minX, r.maxX); addH(r.maxY, r.minX, r.maxX)
                }
            }
            for r in rects where r.height > 3 {
                if r.width < 3 { rules.append((r.midX, r.minY, r.maxY)) }
                else {
                    rules.append((r.minX, r.minY, r.maxY))
                    rules.append((r.maxX, r.minY, r.maxY))
                }
            }
            if rules.count > 20_000 { rules.removeFirst(rules.count - 20_000) }
            lines.removeAll(); rects.removeAll(); current = nil; start = nil
        }

        func show(_ strings: [PTOperand], opIndex: Int) {
            let fontInfo = gs.fontName.flatMap(font)
            let th = gs.scale
            let tfs = gs.fontSize
            let params = CGAffineTransform(a: CGFloat(tfs * th), b: 0, c: 0, d: CGFloat(tfs), tx: 0, ty: CGFloat(gs.rise))
            guard let fontInfo, fontInfo.isSupported, !lost else {
                let wasLost = lost
                lost = true
                // 估計整串文字的範圍（寧可估大）：每個位元組最多一個字寬，TJ 的位移取絕對值
                let trm = params.concatenating(tm).concatenating(gs.ctm)
                var length: Double = 0
                // Tc／Tw 以未縮放的文字空間為單位，每個字（最壞情況每個位元組都算空白）都會再往後推，換算成字寬
                let spacing = tfs != 0 ? (abs(gs.charSpacing) + abs(gs.wordSpacing)) / abs(tfs) : 0
                for item in strings {
                    if let n = item.number { length += abs(n) / 1000 }
                    if let s = item.string { length += Double(s.count) * (1.1 + spacing) }
                }
                let corners = [CGPoint(x: -0.2, y: -0.4), CGPoint(x: length + 0.5, y: -0.4), CGPoint(x: length + 0.5, y: 1.2), CGPoint(x: -0.2, y: 1.2)]
                    .map { $0.applying(trm) }
                let xs = corners.map(\.x), ys = corners.map(\.y)
                var bounds = CGRect(x: xs.min() ?? 0, y: ys.min() ?? 0, width: (xs.max() ?? 0) - (xs.min() ?? 0), height: (ys.max() ?? 0) - (ys.min() ?? 0))
                if wasLost || !bounds.width.isFinite || !bounds.height.isFinite {
                    // 位置已經不可信：整條水平帶都視為無法編輯
                    bounds = CGRect(x: -1_000_000, y: bounds.minY.isFinite ? bounds.minY - 50 : -1_000_000, width: 2_000_000,
                                    height: bounds.height.isFinite ? bounds.height + 100 : 2_000_000)
                }
                let reason: String
                if case .unsupported(let why)? = fontInfo?.kind { reason = why }
                else if fontInfo == nil { reason = "找不到字型資料" }
                else { reason = "前面的文字無法定位" }
                opaque.append(PTOpaqueText(op: opIndex, bounds: bounds, reason: reason))
                return
            }
            var index = 0
            for item in strings {
                if let n = item.number {
                    tm = CGAffineTransform(translationX: CGFloat(-n / 1000 * tfs * th), y: 0).concatenating(tm)
                    continue
                }
                guard let s = item.string else { continue }
                for (code, length) in fontInfo.codes(in: s) {
                    let w0 = (fontInfo.width(code) ?? 0) / 1000
                    let trm = params.concatenating(tm).concatenating(gs.ctm)
                    let corners = [CGPoint(x: 0, y: -0.2), CGPoint(x: w0, y: -0.2), CGPoint(x: w0, y: 0.85), CGPoint(x: 0, y: 0.85)]
                        .map { $0.applying(trm) }
                    let xs = corners.map(\.x), ys = corners.map(\.y)
                    let box = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
                    let origin = CGPoint.zero.applying(trm)
                    let size = abs(trm.d) > 0.0001 && abs(trm.b) < 0.0001 && abs(trm.c) < 0.0001 ? abs(trm.d) : sqrt(abs(trm.a * trm.d - trm.b * trm.c))
                    let upright = abs(trm.b) < 0.0001 && abs(trm.c) < 0.0001 && trm.a > 0 && trm.d > 0
                    let spacing = gs.charSpacing + (length == 1 && code == 32 ? gs.wordSpacing : 0)
                    let advance = tfs != 0 ? (w0 * tfs + spacing) / tfs * 1000 : 0
                    glyphs.append(PTGlyph(op: opIndex, index: index, box: box, origin: origin, size: size, font: fontInfo,
                                          fill: gs.fill, upright: upright, invisible: gs.render == 3 || gs.render == 7,
                                          code: code, length: length, advance: advance))
                    index += 1
                    let tx = (w0 * tfs + spacing) * th
                    tm = CGAffineTransform(translationX: CGFloat(tx), y: 0).concatenating(tm)
                }
            }
        }

        func nums(_ op: PTContentOperation) -> [Double] { op.operands.compactMap(\.number) }

        for (i, op) in ops.enumerated() {
            let n = nums(op)
            switch op.op {
            case "q": stack.append(gs); if stack.count > 256 { stack.removeFirst() }
            case "Q": if let last = stack.popLast() { gs = last }
            case "cm" where n.count == 6:
                gs.ctm = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5]).concatenating(gs.ctm)
            case "BT": tm = .identity; tlm = .identity; lost = false
            case "Tc" where n.count == 1: gs.charSpacing = n[0]
            case "Tw" where n.count == 1: gs.wordSpacing = n[0]
            case "Tz" where n.count == 1: gs.scale = n[0] / 100
            case "TL" where n.count == 1: gs.leading = n[0]
            case "Ts" where n.count == 1: gs.rise = n[0]
            case "Tr" where n.count == 1: gs.render = ptInt(n[0], 0...7)
            case "Tf":
                if op.operands.count == 2, let name = op.operands[0].name, let size = op.operands[1].number {
                    gs.fontName = name
                    gs.fontSize = size
                }
            case "Td" where n.count == 2:
                lost = false
                tlm = CGAffineTransform(translationX: n[0], y: n[1]).concatenating(tlm); tm = tlm
            case "TD" where n.count == 2:
                lost = false
                gs.leading = -n[1]
                tlm = CGAffineTransform(translationX: n[0], y: n[1]).concatenating(tlm); tm = tlm
            case "Tm" where n.count == 6:
                lost = false
                tlm = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5]); tm = tlm
            case "T*":
                lost = false
                tlm = CGAffineTransform(translationX: 0, y: -gs.leading).concatenating(tlm); tm = tlm
            case "Tj":
                show(op.operands.suffix(1), opIndex: i)
            case "TJ":
                show(op.operands.last?.array ?? [], opIndex: i)
            case "'":
                tlm = CGAffineTransform(translationX: 0, y: -gs.leading).concatenating(tlm); tm = tlm
                show(op.operands.suffix(1), opIndex: i)
            case "\"":
                if op.operands.count == 3, let aw = op.operands[0].number, let ac = op.operands[1].number {
                    gs.wordSpacing = aw
                    gs.charSpacing = ac
                }
                tlm = CGAffineTransform(translationX: 0, y: -gs.leading).concatenating(tlm); tm = tlm
                show(op.operands.suffix(1), opIndex: i)
            case "g" where n.count == 1: gs.fill = PTColor(r: n[0], g: n[0], b: n[0])
            case "rg" where n.count == 3: gs.fill = PTColor(r: n[0], g: n[1], b: n[2])
            case "k" where n.count == 4: gs.fill = cmyk(n)
            case "cs": gs.fill = .black
            case "sc", "scn", "SC", "SCN":
                // 用圖樣上色時，圖樣本身可能畫了字：塗白蓋過去，字仍留在圖樣裡。跟表單物件一樣，無法編輯（寧可擋下）
                if let name = op.operands.last?.name, patternHasText(name, resources: resources, cache: textCache) {
                    opaque.append(PTOpaqueText(op: i, bounds: .infinite, reason: "文字在圖樣內，暫不支援編輯"))
                }
                // 圖樣裡畫了圖片：填色的範圍不好算，當成無限大（塗白一定只蓋到一部分 → 拒絕存檔；改字不受影響）
                if let name = op.operands.last?.name, patternHasImage(name, resources: resources, cache: textCache) {
                    images.append((i, nil, .infinite))
                }
                if op.op == "SC" || op.op == "SCN" { break }
                if n.count == 1 { gs.fill = PTColor(r: n[0], g: n[0], b: n[0]) }
                else if n.count == 3 { gs.fill = PTColor(r: n[0], g: n[1], b: n[2]) }
                else if n.count == 4 { gs.fill = cmyk(n) }
            case "Do":
                if let name = op.operands.last?.name, let bounds = formTextBounds(name, resources: resources, ctm: gs.ctm, cache: textCache) {
                    opaque.append(PTOpaqueText(op: i, bounds: bounds, reason: "表單物件內有文字，或引用了無法確認的內容，暫不支援編輯"))
                } else if let name = op.operands.last?.name, let bounds = imageBounds(name, resources: resources, ctm: gs.ctm, cache: textCache) {
                    images.append((i, name, bounds))
                }
            case "BI":
                // 內嵌圖片畫在單位正方形，經 CTM 放到頁面上
                images.append((i, nil, CGRect(x: 0, y: 0, width: 1, height: 1).applying(gs.ctm)))
            case "m" where n.count == 2:
                current = CGPoint(x: n[0], y: n[1]).applying(gs.ctm); start = current
            case "l" where n.count == 2:
                let p = CGPoint(x: n[0], y: n[1]).applying(gs.ctm)
                if let c = current { lines.append((c, p)) }
                current = p
            case "h":
                if let c = current, let s = start { lines.append((c, s)) }
                current = start
            case "re" where n.count == 4:
                // 只處理沒有旋轉的座標系統
                if abs(gs.ctm.b) < 0.0001 && abs(gs.ctm.c) < 0.0001 {
                    rects.append(CGRect(x: n[0], y: n[1], width: n[2], height: n[3]).applying(gs.ctm).standardized)
                }
            case "S", "s", "B", "B*", "b", "b*":
                paint(stroke: true)
            case "f", "F", "f*":
                paint(stroke: false)
            case "n":
                lines.removeAll(); rects.removeAll(); current = nil; start = nil
            case "BMC":
                marked.append((i, false))
            case "BDC":
                marked.append((i, hasAlternateText(op, resources: resources)))
            case "EMC":
                if let open = marked.popLast() {
                    if open.hasAlt { spans.append((open.bdc, open.bdc..<i)) }
                } else {
                    balanced = false
                }
            default:
                break
            }
        }
        var result = PTPageScan(operations: ops, content: data, glyphs: glyphs, opaque: opaque, markedSpans: spans)
        result.markedBalanced = balanced && marked.isEmpty
        result.rules = rules
        result.gridV = gridV
        result.gridH = gridH
        result.images = images
        return result
    }

    private static func cmyk(_ n: [Double]) -> PTColor {
        PTColor(r: (1 - n[0]) * (1 - n[3]), g: (1 - n[1]) * (1 - n[3]), b: (1 - n[2]) * (1 - n[3]))
    }

    static func inheritedResources(_ page: CGPDFPage) -> CGPDFDictionaryRef? {
        var current = page.dictionary
        var depth = 0
        while let d = current, depth < 32 {
            var r: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(d, "Resources", &r), let r { return r }
            var parent: CGPDFDictionaryRef?
            current = CGPDFDictionaryGetDictionary(d, "Parent", &parent) ? parent : nil
            depth += 1
        }
        return nil
    }

    /// 表單物件（Form XObject）裡有文字時，回傳它在頁面上的範圍。
    private static func formTextBounds(_ name: String, resources: CGPDFDictionaryRef?, ctm: CGAffineTransform, cache: StreamTextCache) -> CGRect? {
        guard let resources else { return nil }
        var xobjects: CGPDFDictionaryRef?
        var stream: CGPDFStreamRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xobjects), let xobjects,
              CGPDFDictionaryGetStream(xobjects, name, &stream), let stream,
              let dict = CGPDFStreamGetDictionary(stream) else { return nil }
        var subtype: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dict, "Subtype", &subtype), let subtype, String(cString: subtype) == "Form" else { return nil }
        guard formHasText(stream, depth: 0, cache: cache) else { return nil }
        return formBounds(dict, ctm: ctm)
    }

    /// 圖片 XObject，或沒有文字但含圖片的表單物件：回傳它在頁面上的範圍。
    private static func imageBounds(_ name: String, resources: CGPDFDictionaryRef?, ctm: CGAffineTransform, cache: StreamTextCache) -> CGRect? {
        guard let resources else { return nil }
        var xobjects: CGPDFDictionaryRef?
        var stream: CGPDFStreamRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xobjects), let xobjects,
              CGPDFDictionaryGetStream(xobjects, name, &stream), let stream,
              let dict = CGPDFStreamGetDictionary(stream) else { return nil }
        var subtype: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dict, "Subtype", &subtype), let subtype else { return nil }
        switch String(cString: subtype) {
        case "Image": return CGRect(x: 0, y: 0, width: 1, height: 1).applying(ctm)
        case "Form": return formHasImage(stream, depth: 0, cache: cache) ? formBounds(dict, ctm: ctm) : nil
        default: return nil
        }
    }

    /// 表單物件（含巢狀表單）有沒有畫圖片；無法讀取或解析時當作有（寧可擋下）。結果跟文字一樣每個串流只算一次。
    private static func formHasImage(_ stream: CGPDFStreamRef, depth: Int, cache: StreamTextCache) -> Bool {
        if let known = cache.images[stream] { return known }
        let result: Bool = {
            guard depth < 8 else { return true }
            var format = CGPDFDataFormat.raw
            guard let data = CGPDFStreamCopyData(stream, &format), format == .raw,
                  let ops = try? PTContentParser.parse(data as Data) else { return true }
            if ops.contains(where: { $0.op == "BI" }) { return true }
            // 沒有自己的資源時沿用外層資源，查不到引用的是什麼：當作有圖（寧可擋下）
            guard let dict = CGPDFStreamGetDictionary(stream) else { return refersToResources(ops) }
            var resources: CGPDFDictionaryRef?, xobjects: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(dict, "Resources", &resources), let resources else { return refersToResources(ops) }
            for op in ops where ["sc", "scn", "SC", "SCN"].contains(op.op) {
                if let name = op.operands.last?.name, patternHasImage(name, resources: resources, depth: depth, cache: cache) { return true }
            }
            guard CGPDFDictionaryGetDictionary(resources, "XObject", &xobjects), let xobjects else { return ops.contains { $0.op == "Do" } }
            for op in ops where op.op == "Do" {
                var child: CGPDFStreamRef?
                guard let name = op.operands.last?.name, CGPDFDictionaryGetStream(xobjects, name, &child), let child,
                      let childDict = CGPDFStreamGetDictionary(child) else { continue }
                var subtype: UnsafePointer<CChar>?
                guard CGPDFDictionaryGetName(childDict, "Subtype", &subtype), let subtype else { continue }
                let kind = String(cString: subtype)
                if kind == "Image" || (kind == "Form" && formHasImage(child, depth: depth + 1, cache: cache)) { return true }
            }
            return false
        }()
        cache.images[stream] = result
        return result
    }

    /// 資源裡的圖樣有沒有畫圖片。
    private static func patternHasImage(_ name: String, resources: CGPDFDictionaryRef?, depth: Int = 0, cache: StreamTextCache) -> Bool {
        guard let resources else { return false }
        var patterns: CGPDFDictionaryRef?
        var stream: CGPDFStreamRef?
        guard CGPDFDictionaryGetDictionary(resources, "Pattern", &patterns), let patterns,
              CGPDFDictionaryGetStream(patterns, name, &stream), let stream else { return false }
        return formHasImage(stream, depth: depth + 1, cache: cache)
    }

    /// 內容有沒有引用資源（畫 XObject 或用具名的圖樣上色）。
    private static func refersToResources(_ ops: [PTContentOperation]) -> Bool {
        ops.contains { $0.op == "Do" || (["sc", "scn", "SC", "SCN"].contains($0.op) && $0.operands.last?.name != nil) }
    }

    /// 一頁實際會畫到的 XObject 與圖樣串流（含表單、圖樣裡巢狀畫的），用串流指標當身分。
    /// skipping：不算進去的頁面指令（塗白時要刪掉的）；only：只算這些頁面指令（算出被刪掉的指令畫到哪些物件），此時不含註解。
    /// complete = false 表示有內容無法解析，結果不可信。
    static func drawnStreams(_ page: CGPDFPage, skipping: Set<Int> = [], only: Set<Int>? = nil) -> (streams: Set<UnsafeRawPointer>, complete: Bool) {
        var drawn = Set<UnsafeRawPointer>()
        var complete = true
        func lookup(_ category: String, _ name: String, _ res: CGPDFDictionaryRef?) -> CGPDFStreamRef? {
            guard let res else { return nil }
            var d: CGPDFDictionaryRef?, s: CGPDFStreamRef?
            guard CGPDFDictionaryGetDictionary(res, category, &d), let d, CGPDFDictionaryGetStream(d, name, &s), let s else { return nil }
            return s
        }
        func walk(_ ops: [PTContentOperation], _ res: CGPDFDictionaryRef?, depth: Int, skip: Set<Int>, only: Set<Int>? = nil) {
            guard depth < 8 else { complete = false; return }
            for (i, op) in ops.enumerated() where !skip.contains(i) && (only?.contains(i) ?? true) {
                let isPaint = ["sc", "scn", "SC", "SCN"].contains(op.op)
                guard op.op == "Do" || isPaint, let name = op.operands.last?.name,
                      let s = lookup(op.op == "Do" ? "XObject" : "Pattern", name, res) else { continue }
                // 已經走過的不再展開（同一個串流被引用很多次時避免指數爆量）
                guard drawn.insert(UnsafeRawPointer(s.rawValue)).inserted, let dict = CGPDFStreamGetDictionary(s) else { continue }
                var subtype: UnsafePointer<CChar>?
                if op.op == "Do", CGPDFDictionaryGetName(dict, "Subtype", &subtype), let subtype, String(cString: subtype) != "Form" { continue }
                var format = CGPDFDataFormat.raw
                guard let data = CGPDFStreamCopyData(s, &format), format == .raw, let inner = try? PTContentParser.parse(data as Data) else {
                    complete = false; continue
                }
                var own: CGPDFDictionaryRef?
                walk(inner, CGPDFDictionaryGetDictionary(dict, "Resources", &own) ? own : res, depth: depth + 1, skip: [])
            }
        }
        guard let data = content(of: page), let ops = try? PTContentParser.parse(data) else { return ([], false) }
        walk(ops, inheritedResources(page), depth: 0, skip: skipping, only: only)
        if only != nil { return (drawn, complete) }
        // 註解的外觀（印章、簽名註解）也會畫圖片，而且可能跟頁面共用同一個物件
        var annots: CGPDFArrayRef?
        if let dict = page.dictionary, CGPDFDictionaryGetArray(dict, "Annots", &annots), let annots {
            for k in 0..<min(CGPDFArrayGetCount(annots), 10_000) {
                var annot: CGPDFDictionaryRef?, ap: CGPDFDictionaryRef?
                guard CGPDFArrayGetDictionary(annots, k, &annot), let annot, CGPDFDictionaryGetDictionary(annot, "AP", &ap), let ap else { continue }
                for key in ["N", "R", "D"] {
                    var normal: CGPDFStreamRef?, states: CGPDFDictionaryRef?
                    var appearances: [CGPDFStreamRef] = []
                    if CGPDFDictionaryGetStream(ap, key, &normal), let normal { appearances.append(normal) }
                    else if CGPDFDictionaryGetDictionary(ap, key, &states), let states {
                        CGPDFDictionaryApplyBlock(states, { _, object, _ in
                            var st: CGPDFStreamRef?
                            if CGPDFObjectGetValue(object, .stream, &st), let st { appearances.append(st) }
                            return true
                        }, nil)
                    }
                    for stream in appearances {
                        var format = CGPDFDataFormat.raw
                        guard let d = CGPDFStreamCopyData(stream, &format), format == .raw, let inner = try? PTContentParser.parse(d as Data),
                              let sd = CGPDFStreamGetDictionary(stream) else { complete = false; continue }
                        var own: CGPDFDictionaryRef?
                        walk(inner, CGPDFDictionaryGetDictionary(sd, "Resources", &own) ? own : nil, depth: 1, skip: [])
                    }
                }
            }
        }
        return (drawn, complete)
    }

    /// 文件裡所有頁面資源（含繼承、表單與圖樣的資源、註解外觀）找得到的圖片：串流身分 → 解碼後的資料。
    /// 不管有沒有被畫出來，只要找得到就會被寫進檔案；用來在存檔後確認刪掉的圖片資料真的不在了。
    static func reachableImages(_ doc: CGPDFDocument) -> [UnsafeRawPointer: Data] {
        var out: [UnsafeRawPointer: Data] = [:]
        var visited = Set<UnsafeRawPointer>()
        func resources(_ res: CGPDFDictionaryRef, depth: Int) {
            guard depth < 16, visited.insert(UnsafeRawPointer(res.rawValue)).inserted else { return }
            for category in ["XObject", "Pattern"] {
                var d: CGPDFDictionaryRef?
                guard CGPDFDictionaryGetDictionary(res, category, &d), let d else { continue }
                CGPDFDictionaryApplyBlock(d, { _, object, _ in
                    var s: CGPDFStreamRef?
                    if CGPDFObjectGetValue(object, .stream, &s), let s { stream(s, depth: depth + 1) }
                    return true
                }, nil)
            }
        }
        func stream(_ s: CGPDFStreamRef, depth: Int) {
            let key = UnsafeRawPointer(s.rawValue)
            guard out[key] == nil, let dict = CGPDFStreamGetDictionary(s) else { return }
            var subtype: UnsafePointer<CChar>?
            if CGPDFDictionaryGetName(dict, "Subtype", &subtype), let subtype, String(cString: subtype) == "Image" {
                var format = CGPDFDataFormat.raw
                out[key] = (CGPDFStreamCopyData(s, &format) as Data?) ?? Data()
                return
            }
            var own: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(dict, "Resources", &own), let own { resources(own, depth: depth) }
        }
        for p in 0..<doc.numberOfPages {
            guard let page = doc.page(at: p + 1) else { continue }
            if let res = inheritedResources(page) { resources(res, depth: 0) }
            var annots: CGPDFArrayRef?
            guard let dict = page.dictionary, CGPDFDictionaryGetArray(dict, "Annots", &annots), let annots else { continue }
            for k in 0..<min(CGPDFArrayGetCount(annots), 10_000) {
                var annot: CGPDFDictionaryRef?, ap: CGPDFDictionaryRef?
                guard CGPDFArrayGetDictionary(annots, k, &annot), let annot, CGPDFDictionaryGetDictionary(annot, "AP", &ap), let ap else { continue }
                CGPDFDictionaryApplyBlock(ap, { _, object, _ in
                    var s: CGPDFStreamRef?, states: CGPDFDictionaryRef?
                    if CGPDFObjectGetValue(object, .stream, &s), let s { stream(s, depth: 1) }
                    else if CGPDFObjectGetValue(object, .dictionary, &states), let states {
                        CGPDFDictionaryApplyBlock(states, { _, o, _ in
                            var st: CGPDFStreamRef?
                            if CGPDFObjectGetValue(o, .stream, &st), let st { stream(st, depth: 1) }
                            return true
                        }, nil)
                    }
                    return true
                }, nil)
            }
        }
        return out
    }

    /// 表單物件的 BBox 經 Matrix 與 CTM 換到頁面上的範圍；沒有 BBox 時是無限大。
    private static func formBounds(_ dict: CGPDFDictionaryRef, ctm: CGAffineTransform) -> CGRect {
        var bbox: CGPDFArrayRef?
        var rect = CGRect.infinite
        if CGPDFDictionaryGetArray(dict, "BBox", &bbox), let bbox, CGPDFArrayGetCount(bbox) == 4 {
            var v = [CGPDFReal](repeating: 0, count: 4)
            for i in 0..<4 { CGPDFArrayGetNumber(bbox, i, &v[i]) }
            rect = CGRect(x: min(v[0], v[2]), y: min(v[1], v[3]), width: abs(v[2] - v[0]), height: abs(v[3] - v[1]))
        }
        var matrix = CGAffineTransform.identity
        var m: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(dict, "Matrix", &m), let m, CGPDFArrayGetCount(m) == 6 {
            var v = [CGPDFReal](repeating: 0, count: 6)
            for i in 0..<6 { CGPDFArrayGetNumber(m, i, &v[i]) }
            matrix = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
        }
        guard !rect.isInfinite else { return .infinite }
        return rect.applying(matrix.concatenating(ctm))
    }

    /// 資源裡的圖樣（Tiling Pattern 是一個內容串流）有沒有畫字。漸層圖樣是字典，不會有字。
    private static func patternHasText(_ name: String, resources: CGPDFDictionaryRef?, depth: Int = 0, cache: StreamTextCache) -> Bool {
        guard let resources else { return false }
        var patterns: CGPDFDictionaryRef?
        var stream: CGPDFStreamRef?
        guard CGPDFDictionaryGetDictionary(resources, "Pattern", &patterns), let patterns,
              CGPDFDictionaryGetStream(patterns, name, &stream), let stream else { return false }
        return formHasText(stream, depth: depth + 1, cache: cache)
    }

    /// 表單物件的內容（含巢狀表單）有沒有畫字的指令；無法讀取或解析時當作有，寧可擋下也不讓舊字殘留。
    /// 一次掃描內，每個串流有沒有字只算一次。只限深度不夠：每層重複引用下一層 k 次，呼叫次數是 k 的深度次方
    /// （1 KB 的檔案就能讓掃描卡上幾十分鐘）。深度上限造成的「當作有字」也會被快取，結果只會更保守。
    final class StreamTextCache {
        var results: [CGPDFStreamRef: Bool] = [:]
        var images: [CGPDFStreamRef: Bool] = [:]
    }

    private static func formHasText(_ stream: CGPDFStreamRef, depth: Int, cache: StreamTextCache) -> Bool {
        let key = stream
        if let known = cache.results[key] { return known }
        let result = formHasTextUncached(stream, depth: depth, cache: cache)
        cache.results[key] = result
        return result
    }

    private static func formHasTextUncached(_ stream: CGPDFStreamRef, depth: Int, cache: StreamTextCache) -> Bool {
        guard depth < 8 else { return true }
        var format = CGPDFDataFormat.raw
        guard let data = CGPDFStreamCopyData(stream, &format), format == .raw,
              let ops = try? PTContentParser.parse(data as Data) else { return true }
        let textOps: Set<String> = ["Tj", "TJ", "'", "\""]
        if ops.contains(where: { textOps.contains($0.op) }) { return true }
        // 沒有自己的 /Resources（舊式寫法）時會沿用外層資源：引用了別的物件就查不到內容，當作有（寧可擋下）
        guard let dict = CGPDFStreamGetDictionary(stream) else { return refersToResources(ops) }
        var resources: CGPDFDictionaryRef?
        var xobjects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dict, "Resources", &resources), let resources else { return refersToResources(ops) }
        for op in ops where ["sc", "scn", "SC", "SCN"].contains(op.op) {
            if let name = op.operands.last?.name, patternHasText(name, resources: resources, depth: depth, cache: cache) { return true }
        }
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xobjects), let xobjects else { return ops.contains { $0.op == "Do" } }
        for op in ops where op.op == "Do" {
            var child: CGPDFStreamRef?
            if let name = op.operands.last?.name, CGPDFDictionaryGetStream(xobjects, name, &child), let child,
               let childDict = CGPDFStreamGetDictionary(child) {
                var subtype: UnsafePointer<CChar>?
                if CGPDFDictionaryGetName(childDict, "Subtype", &subtype), let subtype, String(cString: subtype) == "Form",
                   formHasText(child, depth: depth + 1, cache: cache) { return true }
            }
        }
        return false
    }

    /// BDC 的屬性有 ActualText／Alt／E（替代文字）時，刪除範圍內的字也要一併移除這些屬性，避免舊文字留在檔案裡。
    private static func hasAlternateText(_ op: PTContentOperation, resources: CGPDFDictionaryRef?) -> Bool {
        let keys = ["ActualText", "Alt", "E"]
        if let dict = op.operands.last?.dictionary { return keys.contains { dict[$0] != nil } }
        if let name = op.operands.last?.name, let resources {
            var props: CGPDFDictionaryRef?
            var d: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(resources, "Properties", &props), let props,
               CGPDFDictionaryGetDictionary(props, name, &d), let d {
                var object: CGPDFObjectRef?
                return keys.contains { CGPDFDictionaryGetObject(d, $0, &object) }
            }
        }
        return false
    }
}
