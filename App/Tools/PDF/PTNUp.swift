import PDFKit
import SwiftUI
import UniformTypeIdentifiers

extension PDFToolCatalog {
    static let nup = ToolDefinition(
        id: "pdf.nup",
        category: .pdf,
        title: "拼版（一張紙多頁）",
        subtitle: "把多頁排在同一張紙上，適合節省紙張或印講義；也能排成對折裝訂的小冊子。",
        symbol: "square.grid.2x2",
        badge: "PDF",
        inputTypes: [.pdf],
        inputLabel: "PDF 檔案",
        actionTitle: "開始拼版",
        keywords: ["n-up", "nup", "booklet", "handout", "拼版", "小冊子", "講義", "一頁多張", "合併頁面", "縮印"],
        quickActions: [
            "pdf.nup-two": { PTNUpSession.job(layout: .two, paper: .same, orientation: .auto, borders: true) },
        ],
        makeSession: { PTNUpSession() }
    )
}

enum PTNUpLayout: String, Sendable {
    case two, four, six, nine, booklet

    var perSheet: Int {
        switch self {
        case .two, .booklet: return 2
        case .four: return 4
        case .six: return 6
        case .nine: return 9
        }
    }

    var tag: String { self == .booklet ? "小冊子" : "拼版\(perSheet)頁" }
}

enum PTSheetPaper: String, Sendable { case same, a4, letter }
enum PTSheetOrientation: String, Sendable { case auto, landscape, portrait }

/// 拼版的版面計算（不碰檔案，可單獨檢查）。座標：新頁面，左下為原點。
enum PTNUpGeometry {
    /// 頁面實際顯示的大小（套用 /Rotate 之後）與旋轉角度。
    static func display(_ page: CGPDFPage) -> (size: CGSize, rotation: Int) {
        let box = page.getBoxRect(.cropBox)
        let r = ((Int(page.rotationAngle) % 360) + 360) % 360
        return (r % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width), r)
    }

    /// 紙張大小（直向）。same 用第一頁的顯示大小。
    static func paperSize(_ paper: PTSheetPaper, first: CGSize) -> CGSize {
        switch paper {
        case .a4: return CGSize(width: 595.28, height: 841.89)
        case .letter: return CGSize(width: 612, height: 792)
        case .same: return CGSize(width: min(first.width, first.height), height: max(first.width, first.height))
        }
    }

    /// 每張紙的欄數與列數。
    static func grid(_ layout: PTNUpLayout, landscape: Bool) -> (cols: Int, rows: Int) {
        switch layout {
        case .two, .booklet: return landscape ? (2, 1) : (1, 2)
        case .four: return (2, 2)
        case .six: return landscape ? (3, 2) : (2, 3)
        case .nine: return (3, 3)
        }
    }

    /// 紙張方向：自動時，頁面是直向的話 2、6 頁排橫向紙，4、9 頁排直向紙；頁面是橫向的話相反。小冊子一律橫向。
    static func isLandscape(_ layout: PTNUpLayout, orientation: PTSheetOrientation, firstPageIsPortrait: Bool) -> Bool {
        // 小冊子的方向選項在畫面上是隱藏的，但先前選過的值還留著，所以要先判斷
        if layout == .booklet { return true }
        switch orientation {
        case .landscape: return true
        case .portrait: return false
        case .auto:
            return (layout == .two || layout == .six) ? firstPageIsPortrait : !firstPageIsPortrait
        }
    }

    /// 頁面座標 → 顯示座標（原點在左下，裁切框左下角為 0，順時針旋轉 /Rotate 度）。
    static func pageToDisplay(_ page: CGPDFPage) -> CGAffineTransform {
        let box = page.getBoxRect(.cropBox)
        let (_, rotation) = display(page)
        let w = box.width, h = box.height, x0 = box.minX, y0 = box.minY
        switch rotation {
        case 90: return CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: -y0, ty: w + x0)
        case 180: return CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w + x0, ty: h + y0)
        case 270: return CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h + y0, ty: -x0)
        default: return CGAffineTransform(a: 1, b: 0, c: 0, d: 1, tx: -x0, ty: -y0)
        }
    }

    /// 把一頁縮放置中放進 cell；回傳放置資訊與實際佔用的矩形。
    static func place(_ page: CGPDFPage, in cell: CGRect) -> (placement: PTPlacement, used: CGRect) {
        let size = display(page).size
        let base = pageToDisplay(page)
        let scale = min(cell.width / max(size.width, 1), cell.height / max(size.height, 1))
        let used = CGRect(x: cell.minX + (cell.width - size.width * scale) / 2, y: cell.minY + (cell.height - size.height * scale) / 2,
                          width: size.width * scale, height: size.height * scale)
        let matrix = base.concatenating(CGAffineTransform(scaleX: scale, y: scale)).concatenating(CGAffineTransform(translationX: used.minX, y: used.minY))
        return (PTPlacement(page: page, matrix: matrix), used)
    }

    /// 小冊子的頁序：每張紙正反面各兩頁，回傳 (左, 右) 的頁碼（從 1 起算，超過總頁數的是補的空白頁，用 nil 表示）。
    static func bookletOrder(pageCount n: Int) -> [(left: Int?, right: Int?)] {
        let padded = (n + 3) / 4 * 4
        func page(_ p: Int) -> Int? { p <= n ? p : nil }
        var out: [(Int?, Int?)] = []
        for k in 0..<(padded / 4) {
            out.append((page(padded - 2 * k), page(1 + 2 * k)))       // 正面：最後一頁在左、第一頁在右
            out.append((page(2 + 2 * k), page(padded - 1 - 2 * k)))   // 背面
        }
        return out.map { (left: $0.0, right: $0.1) }
    }
}

final class PTNUpSession: PTSession {
    @Published var layout: PTNUpLayout = .two
    @Published var paper: PTSheetPaper = .same
    @Published var orientation: PTSheetOrientation = .auto
    @Published var borders = true

    override func optionsView() -> AnyView { AnyView(PTNUpOptions(session: self)) }

    override func makeJob() -> ToolJob { Self.job(layout: layout, paper: paper, orientation: orientation, borders: borders) }

    nonisolated static func job(layout: PTNUpLayout, paper: PTSheetPaper, orientation: PTSheetOrientation, borders: Bool) -> ToolJob {
        .perFile { file, context in
            let doc = try PTPDF.open(file)
            guard let cg = doc.documentRef, cg.numberOfPages > 0 else { throw ConversionError.unreadable(file.lastPathComponent) }
            let pages = (1...cg.numberOfPages).compactMap { cg.page(at: $0) }
            // 讀不到的頁面不能靜默略過：講義會缺頁，小冊子的頁序也會整個錯位
            let missing = (1...cg.numberOfPages).filter { cg.page(at: $0) == nil }
            guard missing.isEmpty else {
                throw ConversionError.unreadable("「\(file.lastPathComponent)」第 \(missing.prefix(10).map(String.init).joined(separator: "、")) 頁讀不出來，拼版會缺頁，已停止。")
            }
            guard let first = pages.first else { throw ConversionError.unreadable(file.lastPathComponent) }
            let firstSize = PTNUpGeometry.display(first).size
            let landscape = PTNUpGeometry.isLandscape(layout, orientation: orientation, firstPageIsPortrait: firstSize.height >= firstSize.width)
            let paperSize = PTNUpGeometry.paperSize(paper, first: firstSize)
            let sheet = landscape ? CGSize(width: paperSize.height, height: paperSize.width) : paperSize
            let (cols, rows) = PTNUpGeometry.grid(layout, landscape: landscape)
            let margin: CGFloat = layout == .booklet ? 14 : 18
            let gap: CGFloat = layout == .booklet ? 0 : 10
            let cellW = (sheet.width - 2 * margin - CGFloat(cols - 1) * gap) / CGFloat(cols)
            let cellH = (sheet.height - 2 * margin - CGFloat(rows - 1) * gap) / CGFloat(rows)
            func cell(_ index: Int) -> CGRect {
                let r = index / cols, c = index % cols
                return CGRect(x: margin + CGFloat(c) * (cellW + gap), y: sheet.height - margin - CGFloat(r + 1) * cellH - CGFloat(r) * gap, width: cellW, height: cellH)
            }

            let writer = PTPDFWriter()
            writer.retain(doc)
            writer.isCancelled = { Task.isCancelled }
            // 每一張紙要放哪幾頁（nil＝空白）
            let sheets: [[CGPDFPage?]]
            if layout == .booklet {
                sheets = PTNUpGeometry.bookletOrder(pageCount: pages.count).map { pair in
                    [pair.left.map { pages[$0 - 1] }, pair.right.map { pages[$0 - 1] }]
                }
            } else {
                let n = layout.perSheet
                sheets = stride(from: 0, to: pages.count, by: n).map { start in pages[start..<min(start + n, pages.count)].map { Optional($0) } }
            }
            for (si, group) in sheets.enumerated() {
                try context.checkCancellation()
                context.progress(Double(si) / Double(sheets.count) * 0.6, "排版第 \(si + 1)／\(sheets.count) 張…")
                var placements: [PTPlacement] = []
                var frames: [CGRect] = []
                for (i, page) in group.enumerated() {
                    guard let page else { continue }
                    let placed = PTNUpGeometry.place(page, in: cell(i))
                    placements.append(placed.placement)
                    frames.append(placed.used)
                }
                writer.addSheet(size: sheet, placements: placements, borders: borders ? frames : [])
            }
            writer.info = PTPDF.info(of: doc)
            writer.progress = { context.progress(0.6 + 0.35 * $0) }
            let tmp = try context.makeWorkDirectory().appendingPathComponent("nup.pdf")
            do { try writer.write(to: tmp) } catch let error as ConversionError { throw error } catch {
                throw ConversionError.other("這份 PDF 的結構無法拼版。")
            }
            return [try context.deliver(tmp, as: context.outputName(for: file, tag: layout.tag, ext: "pdf"), for: file)]
        }
    }
}

private struct PTNUpOptions: View {
    @ObservedObject var session: PTNUpSession

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            OptionGroup(title: "版式", systemImage: "square.grid.2x2") {
                ChoiceCards(selection: $session.layout, choices: [
                    OptionChoice(value: .two, title: "每張 2 頁", subtitle: "左右並排", systemImage: "rectangle.split.2x1"),
                    OptionChoice(value: .four, title: "每張 4 頁", subtitle: "2 × 2", systemImage: "square.grid.2x2"),
                    OptionChoice(value: .six, title: "每張 6 頁", subtitle: "3 × 2", systemImage: "rectangle.split.3x1"),
                    OptionChoice(value: .nine, title: "每張 9 頁", subtitle: "3 × 3", systemImage: "square.grid.3x3"),
                    OptionChoice(value: .booklet, title: "小冊子", subtitle: "雙面印後對折裝訂", systemImage: "book"),
                ])
            }
            if session.layout == .booklet {
                OptionNote(text: "頁數會補成 4 的倍數。請用「雙面列印、沿短邊翻頁」，印完把整疊紙對折即可。", systemImage: "info.circle")
            }
            OptionGroup(title: "紙張", systemImage: "doc") {
                VStack(alignment: .leading, spacing: 12) {
                    ChoiceCards(selection: $session.paper, choices: [
                        OptionChoice(value: .same, title: "與原檔相同", subtitle: "用第一頁的大小", systemImage: "doc"),
                        OptionChoice(value: .a4, title: "A4", subtitle: "210 × 297 mm", systemImage: "doc"),
                        OptionChoice(value: .letter, title: "Letter", subtitle: "8.5 × 11 in", systemImage: "doc"),
                    ])
                    if session.layout != .booklet {
                        ChoiceCards(selection: $session.orientation, choices: [
                            OptionChoice(value: .auto, title: "自動", subtitle: "依頁面方向", systemImage: "wand.and.stars"),
                            OptionChoice(value: .landscape, title: "橫向", subtitle: "", systemImage: "rectangle"),
                            OptionChoice(value: .portrait, title: "直向", subtitle: "", systemImage: "rectangle.portrait"),
                        ])
                    }
                }
            }
            OptionGroup(title: "外觀", systemImage: "square.dashed") {
                OptionToggle(title: "每頁加細框線", subtitle: "方便裁切，也讓頁與頁的界線清楚。", isOn: $session.borders)
            }
        }
    }
}
