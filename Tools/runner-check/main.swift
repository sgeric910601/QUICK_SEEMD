import AppKit
import SwiftUI
// 右鍵執行佇列：20 個工作各送出 500 則進度後立刻結束。最後狀態要是「完成」、訊息與總結是最後一則，
// 而且整批要在 10 秒內跑完（進度更新若每次都重排面板，會拖到 40 秒以上）。
// 另外檢查通知面板：工作再多也只顯示幾列，其餘收成一行計數。用法：runner-check [截圖資料夾]
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
var failures = 0
func check(_ ok: Bool, _ m: String) { print(ok ? "  ✓ \(m)" : "  ✗ \(m)"); if !ok { failures += 1 } }
let f = FileManager.default.temporaryDirectory.appendingPathComponent("runner-check.pdf")
MainActor.assumeIsolated {
    let r = QuickActionRunner.shared
    for round in 0..<20 {
        r.enqueue(title: "t\(round)", symbol: "doc", tint: .blue, files: [f], toolID: nil, job: ToolJob { _, ctx in
            for i in 0..<500 { ctx.progress(Double(i) / 500, "處理 \(i)") }
            ctx.progress(1, "總結 \(round)")
            return []
        })
    }
    let t0 = Date(); let deadline = Date().addingTimeInterval(120)
    while r.items.contains(where: { $0.isActive }) && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    let items = r.items
    let elapsed = Date().timeIntervalSince(t0)
    for it in items where !(it.message == it.summary && it.progress == 1) { print("   ", it.title, it.status, it.progress, it.message, "|", it.summary) }
    check(!items.isEmpty && items.allSatisfy { if case .done = $0.status { return true } else { return false } }, "全部完成")
    check(items.allSatisfy { $0.summary == "總結 " + $0.title.dropFirst() && $0.message == $0.summary }, "每個項目的訊息與總結都是最後一則")
    check(items.allSatisfy { $0.progress == 1 }, "進度 100%")
    check(elapsed < 10, "整批在 10 秒內完成（\(String(format: "%.1f", elapsed)) 秒）")
}

print("通知面板")
MainActor.assumeIsolated {
    typealias Item = QuickActionRunner.Item
    func item(_ s: Item.Status) -> Item { var i = Item(title: "x", symbol: "doc", tint: .blue, files: [f], toolID: nil); i.status = s; return i }
    func name(_ i: Item) -> String { switch i.status { case .running: "R"; case .failed: "F"; case .done: "D"; case .waiting: "W" } }
    let mixed = (0..<6).map { _ in item(.done([])) } + [item(.failed("x"))] + [item(.running)] + (0..<12).map { _ in item(.waiting) }
    let v = QuickActionHUDView.visible(mixed)
    check(v.shown.map(name).joined() == "DDFR" && v.waiting == 12 && v.done == 4, "20 個工作只顯示 4 列：最近 2 個完成＋失敗＋執行中，其餘計數（\(v.shown.map(name).joined()) 等待 \(v.waiting) 完成 \(v.done)）")
    let onlyWaiting = QuickActionHUDView.visible((0..<6).map { _ in item(.waiting) })
    check(onlyWaiting.shown.count == 4 && onlyWaiting.waiting == 2, "全部還在等待：顯示最早的 4 個，其餘計數")
    let few = QuickActionHUDView.visible([item(.done([])), item(.running), item(.waiting)])
    check(few.shown.count == 3 && few.waiting == 0 && few.done == 0, "不超過 4 個時全部顯示")

    // 執行途中把面板畫出來，高度不能超過 5 列
    let r = QuickActionRunner.shared
    for n in 0..<20 {
        r.enqueue(title: "大量工作 \(n)", symbol: "doc", tint: .blue, files: [f], toolID: nil, job: ToolJob { _, ctx in
            for i in 0..<10 { ctx.progress(Double(i) / 10, "處理 \(i)"); try await Task.sleep(nanoseconds: 20_000_000) }
            return []
        })
    }
    RunLoop.main.run(until: Date().addingTimeInterval(1.1))
    let renderer = ImageRenderer(content: QuickActionHUDView(onHover: { _ in }).environmentObject(r).environment(\.colorScheme, .light))
    renderer.scale = 2
    if let img = renderer.cgImage {
        let height = CGFloat(img.height) / 2
        check(height < 5 * 108, "執行途中面板高度 \(Int(height))pt（20 個工作）")
        if CommandLine.arguments.count > 1 {
            try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("hud.png"))
        }
    } else { check(false, "畫不出面板") }
    for it in r.items { r.cancel(it.id) }
}

print(failures == 0 ? "\n全部通過" : "\n\(failures) 項失敗"); exit(failures == 0 ? 0 : 1)
