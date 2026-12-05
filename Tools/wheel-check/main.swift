import AppKit
import SwiftUI
// 輪盤文字不可跨出自己的格子：同一格有字／無字各畫一次，差異像素必須都在該扇形內、離格線至少 6pt。
// 標題用程式裡所有右鍵動作、檔案動作與轉換格式名稱，3～10 格、一般與滑過狀態都檢查。
// 用法：wheel-check [截圖資料夾]
var failures = 0
let titles: [String] = MainActor.assumeIsolated {
    var t = QuickActionManifest.all.map { WheelCatalog.shortTitle($0.title) }
    t += WheelFileAction.allCases.map(\.title)
    t += ConversionFormats.all.map(\.displayName)
    return Array(Set(t)).sorted { $0.count > $1.count }
}
print("標題數：\(titles.count)，最長：\(titles.prefix(5))")
let scale: CGFloat = 2
MainActor.assumeIsolated {
    @MainActor func render(_ model: WheelModel) -> CGImage {
        let r = ImageRenderer(content: WheelView(model: model).environment(\.colorScheme, .light))
        r.scale = scale
        return r.cgImage!
    }
    func pixels(_ img: CGImage) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: img.width * img.height * 4)
        let ctx = CGContext(data: &buf, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: img.width * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return buf
    }
    for n in 3...10 {
        var worstOut = -999.0, badSegs = Set<Int>()
        for round in 0..<((titles.count + n - 1) / n) { for hover in [false, true] {
            for i in 0..<n {
                @MainActor func model(blank: Bool) -> WheelModel {
                    let m = WheelModel()
                    m.segments = (0..<n).map { j in
                        let t = titles[(j + n * round) % titles.count]
                        return WheelSegment(id: "s\(j)", title: (blank && j == i) ? "" : t, subtitle: nil,
                                            symbol: (blank && j == i) ? "" : "doc.on.doc", tint: .blue, action: .openApp)
                    }
                    m.hovered = hover ? i : nil
                    m.appeared = true
                    return m
                }
                let a = render(model(blank: false)), b = render(model(blank: true))
                let pa = pixels(a), pb = pixels(b)
                let w = a.width, h = a.height
                let cx = Double(w) / 2, cy = Double(h) / 2
                let width = 360.0 / Double(n)
                let mid = (Double(i) * width - 90) * .pi / 180, half = width / 2 * .pi / 180
                for y in 0..<h { for x in 0..<w {
                    let k = (y * w + x) * 4
                    let d = abs(Int(pa[k]) - Int(pb[k])) + abs(Int(pa[k+1]) - Int(pb[k+1])) + abs(Int(pa[k+2]) - Int(pb[k+2]))
                    guard d > 60 else { continue }
                    let dx = (Double(x) - cx) / Double(scale), dy = (Double(y) - cy) / Double(scale)
                    let ang = atan2(dy, dx) - mid, a2 = atan2(sin(ang), cos(ang))
                    let rr = hypot(dx, dy)
                    let out = max(rr * sin(abs(a2) - half), 68 - rr, rr - 196)
                    worstOut = max(worstOut, out); if out > -6 { badSegs.insert(i) }
                }}
                if n == 10 && i == 1 && round == 0, CommandLine.arguments.count > 1 { try? NSBitmapImageRep(cgImage: a).representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: CommandLine.arguments[1] + "/wheel10\(hover ? "-hover" : "").png")) }
            }
        } }
        let ok = badSegs.isEmpty
        let gap = String(format: "%.1f", -worstOut)
        print(ok ? "  ✓ \(n) 格：文字離格線至少 \(gap)pt" : "  ✗ \(n) 格：第 \(badSegs.sorted()) 格文字離格線只剩 \(gap)pt（要 6pt 以上）")
        if !ok { failures += 1 }
    }
}
// 切換輪盤時的展開起點：10 格停在第 5 格（正下方），換到 6 格要從第 3 格（正下方）開始，不是第 5 格（左上）
do {
    let angle = 5.0 * 360 / 10
    let cases = [(WheelModel.nearestIndex(angle: angle, count: 6), 3), (WheelModel.nearestIndex(angle: 0, count: 7), 0),
                 (WheelModel.nearestIndex(angle: 350, count: 10), 0), (WheelModel.nearestIndex(angle: 90, count: 1), 0)]
    let ok = cases.allSatisfy { $0.0 == $0.1 }
    print(ok ? "  ✓ 切換輪盤時依角度換算展開起點" : "  ✗ 展開起點換算錯誤（\(cases)）")
    if !ok { failures += 1 }
}
// 工具輪盤只放得下 9 格且照清單順序截斷：新加的 PDF 工具不能被擠掉
MainActor.assumeIsolated {
    let pdf = FileManager.default.temporaryDirectory.appendingPathComponent("wheel-check-\(getpid()).pdf")
    FileManager.default.createFile(atPath: pdf.path, contents: Data("%PDF-1.4\n".utf8))
    defer { try? FileManager.default.removeItem(at: pdf) }
    let ids = WheelCatalog.segments(for: [pdf], mode: .tools).map(\.id)
    let wanted = ["pdf.tables-csv", "pdf.repair-pdf", "pdf.nup-two"]
    let missing = wanted.filter { !ids.contains($0) }
    print(missing.isEmpty ? "  ✓ 單一 PDF 的工具輪盤有擷取表格、修復、拼版（共 \(ids.count) 格）"
                          : "  ✗ 單一 PDF 的工具輪盤缺 \(missing)（目前：\(ids)）")
    if !missing.isEmpty { failures += 1 }
}
print(failures == 0 ? "\n全部通過" : "\n\(failures) 項失敗"); exit(failures == 0 ? 0 : 1)
