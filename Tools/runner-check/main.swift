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
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    for it in r.items { r.dismiss(it.id) }
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    check(r.items.isEmpty, "逐一關掉後，淡出結束就清空")
}

print("動畫")
struct Probe: View, Animatable {
    static var seen: [Double] = []
    var value: Double
    var animatableData: Double { get { value } set { value = newValue; Self.seen.append(newValue) } }
    var body: some View { Color.red.frame(width: 20 + value, height: 20) }
}
final class ProbeModel: ObservableObject { @Published var on = false }
struct ProbeHost: View {
    @ObservedObject var model: ProbeModel
    let reduce: Bool
    var body: some View {
        Probe(value: model.on ? 100 : 0).animation(Motion.page, value: model.on).frame(width: 140, height: 40)
            .modifier(ReducedMotion(reduce: reduce))
    }
}
MainActor.assumeIsolated {
    func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    func panel() -> NSPanel {
        NSPanel(contentRect: NSRect(x: 40, y: 40, width: 140, height: 40), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    }
    func steps(reduce: Bool) -> Int {
        let model = ProbeModel(), p = panel()
        p.contentView = NSHostingView(rootView: ProbeHost(model: model, reduce: reduce))
        p.orderFrontRegardless(); wait(0.2)
        Probe.seen = []
        // withAnimation 與 .animation(value:) 兩種都要關得掉
        withAnimation(.linear(duration: 0.2)) { model.on = true }
        wait(0.5); p.orderOut(nil)
        return Probe.seen.filter { $0 > 1 && $0 < 99 }.count
    }
    let normal = steps(reduce: false), reduced = steps(reduce: true)
    check(normal > 0 && reduced == 0, "減少動態效果時沒有中間影格（一般 \(normal)、減少 \(reduced)）")

    check([(0, 90, 90), (270, 0, 90), (0, 270, -90), (90, 0, -90), (90, 270, 180), (0, 0, 0)].allSatisfy { Motion.shortestTurn(from: $0.0, to: $0.1) == $0.2 }, "旋轉走最短方向（270° → 0° 是再轉 90°）")

    let fade = PanelFade(), p = panel()
    var cleaned = 0
    fade.show(p); wait(0.4)
    fade.hide(p) { cleaned += 1 }
    check(p.isVisible, "淡出途中面板還在")
    fade.show(p)
    check(cleaned == 1, "淡出途中又顯示：清理照樣執行")
    wait(0.5)
    check(p.isVisible && p.alphaValue == 1 && cleaned == 1, "舊的淡出不會關掉剛顯示的面板")
    fade.hide(p) { cleaned += 1 }; wait(0.5)
    check(!p.isVisible && cleaned == 2, "淡出後面板關閉，清理只執行一次")
    fade.hide(p) { cleaned += 1 }
    check(cleaned == 3, "面板本來就沒顯示時也會清理")
}

// 自動收起（7 秒後）的淡出途中又來一個新工作：新的要留著，舊的要清掉
MainActor.assumeIsolated {
    let r = QuickActionRunner.shared
    func hud() -> NSWindow? { NSApp.windows.first { $0.isVisible && $0.level == .floating } }
    r.notify(title: "舊的", symbol: "doc", message: "完成")
    let deadline = Date().addingTimeInterval(12)
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    while let w = hud(), w.alphaValue == 1, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    check(hud() != nil && r.items.map(\.title) == ["舊的"], "自動收起：淡出途中內容還在")
    r.notify(title: "新的", symbol: "doc", message: "完成")
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    check(r.items.map(\.title) == ["新的"] && hud()?.alphaValue == 1, "淡出途中加入的新工作留著，面板保持顯示")
}

// 關掉的等待中工作，在淡出途中輪到它也不能執行
MainActor.assumeIsolated {
    final class Flag: @unchecked Sendable { private let lock = NSLock(); private var v = false
        var on: Bool { get { lock.withLock { v } } set { lock.withLock { v = newValue } } } }
    let r = QuickActionRunner.shared, release = Flag(), ran = Flag()
    func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    for it in r.items { r.dismiss(it.id) }
    wait(0.5)
    r.enqueue(title: "A", symbol: "doc", tint: .blue, files: [f], toolID: nil, job: ToolJob { _, _ in
        while !release.on { try await Task.sleep(nanoseconds: 2_000_000) }
        return []
    })
    r.enqueue(title: "B", symbol: "doc", tint: .blue, files: [f], toolID: nil, job: ToolJob { _, _ in ran.on = true; return [] })
    wait(0.5)
    r.dismiss(r.items[0].id)
    r.dismiss(r.items[0].id)
    release.on = true
    wait(0.8)
    check(!ran.on && r.items.isEmpty, "已關掉的等待中工作不會在淡出途中執行")
}

// 浮動暫存：淡出途中內容還在，途中再放進同一個檔案不會被清掉
MainActor.assumeIsolated {
    let shelf = FloatShelf.shared
    func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    let other = f.deletingLastPathComponent().appendingPathComponent("runner-check-2.pdf")
    shelf.add([f, other]); wait(0.4)
    shelf.clear()
    check(shelf.items == [f, other], "清空浮動暫存：淡出途中內容還在")
    shelf.add([f]); wait(0.6)
    check(shelf.items == [f], "淡出途中再放進同一個檔案會留著")
    shelf.remove(f); wait(0.6)
    check(shelf.items.isEmpty, "移除最後一個後清空")
}

// 主視窗右側欄自己的 @State 動畫，外層的減少動態效果也要管得到
struct DetailProbe: View, Animatable {
    static var seen: [Double] = []
    var value: Double
    var animatableData: Double { get { value } set { value = newValue; Self.seen.append(newValue) } }
    var body: some View { Color.red.frame(width: 20 + value, height: 20) }
}
struct DetailState: View {
    @State private var on = false
    var body: some View {
        DetailProbe(value: on ? 100 : 0)
            .onReceive(NotificationCenter.default.publisher(for: .init("runner-check.go"))) { _ in withAnimation(Motion.page) { on = true } }
    }
}
MainActor.assumeIsolated {
    func frames(reduce: Bool) -> Int {
        let w = NSPanel(contentRect: NSRect(x: 60, y: 60, width: 700, height: 400), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.contentView = NSHostingView(rootView: NavigationSplitView { Text("s") } detail: { DetailState() }.modifier(ReducedMotion(reduce: reduce)))
        w.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        DetailProbe.seen = []
        NotificationCenter.default.post(name: .init("runner-check.go"), object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        w.orderOut(nil); w.contentView = nil
        return DetailProbe.seen.filter { $0 > 1 && $0 < 99 }.count
    }
    let normal = frames(reduce: false), reduced = frames(reduce: true)
    check(normal > 0 && reduced == 0, "減少動態效果管得到右側欄內部的狀態（一般 \(normal)、減少 \(reduced)）")
}

print(failures == 0 ? "\n全部通過" : "\n\(failures) 項失敗"); exit(failures == 0 ? 0 : 1)
