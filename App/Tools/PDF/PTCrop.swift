import PDFKit
import SwiftUI
import UniformTypeIdentifiers

extension PDFToolCatalog {
    static let crop = ToolDefinition(
        id: "pdf.crop",
        category: .pdf,
        title: "裁切頁面",
        subtitle: "裁掉四周的邊，或自動裁掉多餘的空白邊；可只處理指定的頁面。",
        symbol: "crop",
        badge: "PDF",
        inputTypes: [.pdf],
        inputLabel: "PDF 檔案",
        actionTitle: "裁切頁面",
        keywords: ["crop", "trim", "margins", "裁切", "裁邊", "邊界", "空白邊", "去邊"],
        makeSession: { PTCropSession() }
    )
}

enum PTCropMode: String, Sendable { case margins, auto }

/// 裁切的版面計算：全部以「看起來的頁面」（已套用旋轉）為準，最後換回頁面座標寫入裁切框。
enum PTCropGeometry {
    static let mm: CGFloat = 72 / 25.4
    /// 裁完最小要剩多少，避免裁出一張看不見的頁面。
    static let minimumSide: CGFloat = 36

    /// 依四邊的邊界（點）算出新的裁切框（頁面座標）。裁過頭時回傳 nil。
    static func crop(_ page: CGPDFPage, top: CGFloat, bottom: CGFloat, left: CGFloat, right: CGFloat) -> CGRect? {
        let size = PTNUpGeometry.display(page).size
        let display = CGRect(x: left, y: bottom, width: size.width - left - right, height: size.height - top - bottom)
        return toPage(display, page)
    }

    /// 顯示座標的矩形 → 頁面座標的裁切框（不超出原本的裁切框）。
    static func toPage(_ display: CGRect, _ page: CGPDFPage) -> CGRect? {
        // 注意：CGRect.width／height 永遠是正的，裁過頭（負尺寸）要看 size 的原始值
        guard display.size.width >= minimumSide, display.size.height >= minimumSide else { return nil }
        let rect = display.applying(PTNUpGeometry.pageToDisplay(page).inverted()).standardized
        let result = rect.intersection(page.getBoxRect(.cropBox))
        return result.isNull || result.width < minimumSide || result.height < minimumSide ? nil : result
    }

    /// 自動找出有內容的範圍（顯示座標，左下為原點）：渲染成低解析度的圖，找出不是白色的像素。整頁空白回傳 nil。
    static func contentBounds(_ page: CGPDFPage) -> CGRect? {
        // 一點一像素；超大的頁面把最長邊限制在 3000 像素（比例用實際圖片大小換算），避免單頁吃掉上 GB 記憶體
        let longest = max(PTNUpGeometry.display(page).size.width, PTNUpGeometry.display(page).size.height, 1)
        let dpi = 72.0 * min(1, 3000 / Double(longest))
        guard let image = CVPDFConverter.render(page: page, dpi: dpi) else { return nil }
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var minX = w, maxX = -1, minY = h, maxY = -1
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                if pixels[i] < 245 || pixels[i + 1] < 245 || pixels[i + 2] < 245 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        // 圖片的列 0 在上方；顯示座標的原點在左下。比例用實際圖片大小換算（超大頁面會被縮小）。
        let size = PTNUpGeometry.display(page).size
        let sx = size.width / CGFloat(w), sy = size.height / CGFloat(h)
        return CGRect(x: CGFloat(minX) * sx, y: size.height - CGFloat(maxY + 1) * sy, width: CGFloat(maxX - minX + 1) * sx, height: CGFloat(maxY - minY + 1) * sy)
    }
}

final class PTCropSession: PTSession {
    @Published var mode: PTCropMode = .margins
    @Published var top = 10.0
    @Published var bottom = 10.0
    @Published var left = 10.0
    @Published var right = 10.0
    @Published var padding = 5.0
    @Published var pages = ""

    override func validate(_ files: [URL]) -> String? {
        if let reason = super.validate(files) { return reason }
        if let count = pageCount, PageRange.parse(pages, pageCount: count) == nil { return "頁碼範圍不正確" }
        if mode == .margins, top + bottom + left + right <= 0 { return "請至少裁掉一邊" }
        return nil
    }

    override func optionsView() -> AnyView { AnyView(PTCropOptions(session: self)) }

    override func makeJob() -> ToolJob {
        Self.job(mode: mode, top: top, bottom: bottom, left: left, right: right, padding: padding, pages: pages)
    }

    /// 邊界與留白都是公釐。
    nonisolated static func job(mode: PTCropMode, top: Double, bottom: Double, left: Double, right: Double, padding: Double, pages: String) -> ToolJob {
        .perFile { file, context in
            let doc = try PTPDF.open(file)
            let list = Set(try PTPDF.pages(pages, count: doc.pageCount, file: file))
            var entries: [PTPageEntry] = []
            var changed = 0
            var skipped: [Int] = []
            for i in 0..<doc.pageCount {
                try context.checkCancellation()
                context.progress(Double(i) / Double(doc.pageCount) * 0.6, "分析第 \(i + 1)／\(doc.pageCount) 頁…")
                var entry = PTPageEntry(doc: doc, index: i)
                if list.contains(i + 1), let ref = doc.page(at: i)?.pageRef {
                    let m = PTCropGeometry.mm
                    var box: CGRect?
                    switch mode {
                    case .margins:
                        box = PTCropGeometry.crop(ref, top: top * m, bottom: bottom * m, left: left * m, right: right * m)
                    case .auto:
                        if let content = autoreleasepool(invoking: { PTCropGeometry.contentBounds(ref) }) {
                            let size = PTNUpGeometry.display(ref).size
                            let pad = padding * m
                            let display = content.insetBy(dx: -pad, dy: -pad).intersection(CGRect(origin: .zero, size: size))
                            box = PTCropGeometry.toPage(display, ref)
                        }
                    }
                    if let box { entry.crop = box; changed += 1 } else { skipped.append(i + 1) }
                }
                entries.append(entry)
            }
            guard changed > 0 else {
                throw ConversionError.other(mode == .auto ? "找不到可以裁切的內容（頁面可能是空白的）。" : "裁切的邊界太大，頁面會剩不到 1.5 公分。請把邊界調小。")
            }
            let tmp = try context.makeWorkDirectory().appendingPathComponent("cropped.pdf")
            try PTAssemble.write(entries, outline: PTOutline.nodes(from: doc, map: { $0 }), info: PTPDF.info(of: doc), to: tmp, context: context, span: 0.6...0.95)
            let note = skipped.isEmpty ? "" : "（略過第 \(skipped.prefix(5).map(String.init).joined(separator: "、"))\(skipped.count > 5 ? " 等" : "") 頁）"
            context.progress(1, "已裁切 \(changed) 頁\(note)")
            return [try context.deliver(tmp, as: context.outputName(for: file, tag: "已裁切", ext: "pdf"), for: file)]
        }
    }
}

private struct PTCropOptions: View {
    @ObservedObject var session: PTCropSession

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            OptionNote(text: "裁切只是縮小頁面可見的範圍，被裁掉的內容仍然留在檔案裡。如果那部分有機密資料，請改用「編輯 PDF」的塗白，它會真正刪除文字。", systemImage: "exclamationmark.shield")
            OptionGroup(title: "裁切方式", systemImage: "crop") {
                ChoiceCards(selection: $session.mode, choices: [
                    OptionChoice(value: .margins, title: "指定邊界", subtitle: "四邊各裁掉固定寬度", systemImage: "rectangle.dashed"),
                    OptionChoice(value: .auto, title: "自動去空白邊", subtitle: "依內容範圍裁切", systemImage: "wand.and.stars"),
                ])
            }
            if session.mode == .margins {
                OptionGroup(title: "裁掉的寬度（公釐）", systemImage: "ruler") {
                    VStack(alignment: .leading, spacing: 12) {
                        OptionSlider(title: "上", value: $session.top, range: 0...100, step: 1, format: { "\(Int($0)) mm" })
                        OptionSlider(title: "下", value: $session.bottom, range: 0...100, step: 1, format: { "\(Int($0)) mm" })
                        OptionSlider(title: "左", value: $session.left, range: 0...100, step: 1, format: { "\(Int($0)) mm" })
                        OptionSlider(title: "右", value: $session.right, range: 0...100, step: 1, format: { "\(Int($0)) mm" })
                    }
                }
            } else {
                OptionGroup(title: "內容外面保留", systemImage: "square.dashed") {
                    OptionSlider(title: "留白", value: $session.padding, range: 0...30, step: 1, format: { "\(Int($0)) mm" })
                }
            }
            OptionGroup(title: "頁面", systemImage: "doc.on.doc") {
                PageRangeField(title: "要裁切的頁面", text: $session.pages, pageCount: session.pageCount)
            }
        }
    }
}
