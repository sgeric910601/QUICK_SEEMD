import AppKit
import PDFKit

// 「編輯 PDF」介面的互動檢查：在程式內建立編輯畫面，直接送出滑鼠／鍵盤事件（不需要輔助使用權限），
// 檢查點選、就地編輯、新增文字、塗白、復原／重做與儲存。
// 用法：pdf-edit-ui-check <含「1,200」文字的 PDF> [截圖輸出資料夾]

var failures = 0
func check(_ ok: Bool, _ message: String) {
    print(ok ? "  ✓ \(message)" : "  ✗ \(message)")
    if !ok { failures += 1 }
}

let args = CommandLine.arguments
guard args.count >= 2 else { print("用法：pdf-edit-ui-check <PDF> [截圖資料夾]"); exit(2) }
let input = URL(fileURLWithPath: args[1])
let shots = args.count >= 3 ? URL(fileURLWithPath: args[2]) : nil

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

@MainActor func runChecks() {
    let session = PTEditSession()
    session.filesDidChange([input])
    guard let doc = session.document, let page = doc.page(at: 0) else { print("無法開啟"); exit(2) }

    let window = NSWindow(contentRect: CGRect(x: -3000, y: 0, width: 820, height: 1000), styleMask: [.titled], backing: .buffered, defer: false)
    let view = PTEditPDFView(frame: CGRect(x: 0, y: 0, width: 820, height: 1000))
    view.session = session
    view.autoScales = true
    view.displayMode = .singlePageContinuous
    view.document = doc
    view.observe()
    window.contentView = view
    window.orderFrontRegardless()
    func pump(_ s: Double = 0.3) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    pump()

    func windowPoint(_ p: CGPoint) -> CGPoint { view.convert(view.convert(p, from: page), to: nil) }
    func event(_ type: NSEvent.EventType, _ p: CGPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: windowPoint(p), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    func click(_ p: CGPoint) { view.mouseDown(with: event(.leftMouseDown, p)); view.mouseUp(with: event(.leftMouseUp, p)); pump(0.1) }
    func typeText(_ text: String, commit: Bool = true) {
        guard let editor = window.firstResponder as? NSTextView else { check(false, "沒有出現文字框"); return }
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        if commit { editor.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
        pump(0.1)
    }
    func snapshot(_ name: String) {
        // 頁面連同預覽註解畫成圖片（PDFView 的分塊繪製無法離屏擷取）
        guard let shots else { return }
        let box = page.bounds(for: .mediaBox)
        let scale: CGFloat = 2
        guard let ctx = CGContext(data: nil, width: Int(box.width * scale), height: Int(box.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: box.width * scale, height: box.height * scale))
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: ctx)
        guard let image = ctx.makeImage() else { return }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(name))
    }
    func previewCount() -> Int { page.annotations.filter { String(describing: type(of: $0)).contains("Preview") }.count }

    print("1. 滑鼠移到表格數字上")
    guard let seg = session.segments(page: 0).first(where: { session.text(of: $0, page: 0) == "1,200" }) else {
        check(false, "找不到「1,200」"); exit(1)
    }
    let center = CGPoint(x: seg.rect.midX, y: seg.rect.midY)
    view.mouseMoved(with: event(.mouseMoved, center))
    pump(0.1)
    check(previewCount() == 1, "標出可編輯範圍")
    snapshot("1-hover.png")

    print("2. 點一下就地修改")
    click(center)
    check(window.firstResponder is NSTextView, "出現文字框，內容可直接修改")
    typeText("9,999")
    check(session.edits.count == 1 && session.edits.first?.text == "9,999", "修改已記錄（1,200 → 9,999）")
    check(previewCount() >= 1, "頁面上顯示修改後的預覽")
    snapshot("2-edited.png")

    print("3. Esc 取消不會留下修改")
    if let other = session.segments(page: 0).first(where: { session.text(of: $0, page: 0) == "1,350" }) {
        click(CGPoint(x: other.rect.midX, y: other.rect.midY))
        if let editor = window.firstResponder as? NSTextView {
            editor.insertText("XXXX", replacementRange: editor.selectedRange())
            editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            pump(0.1)
        }
        check(session.edits.count == 1, "按 Esc 後沒有新增修改")
    }

    print("4. 新增文字")
    session.mode = .add
    pump(0.1)
    let blank = CGPoint(x: page.bounds(for: .mediaBox).midX, y: page.bounds(for: .mediaBox).minY + 120)
    click(blank)
    typeText("已核准")
    check(session.edits.count == 2 && session.edits.last?.kind == .add && session.edits.last?.text == "已核准", "新增的文字已記錄")

    print("5. 塗白")
    session.mode = .whiteout
    pump(0.1)
    let r = CGRect(x: page.bounds(for: .mediaBox).minX + 60, y: blank.y - 60, width: 120, height: 30)
    view.mouseDown(with: event(.leftMouseDown, r.origin))
    view.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: r.midX, y: r.midY)))
    view.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: r.maxX, y: r.maxY)))
    view.mouseUp(with: event(.leftMouseUp, CGPoint(x: r.maxX, y: r.maxY)))
    pump(0.1)
    check(session.edits.count == 3 && session.edits.last?.kind == .whiteout, "拖曳框出塗白範圍")
    snapshot("3-all.png")

    print("6. 復原、重做、刪除")
    session.undo()
    check(session.edits.count == 2, "復原：塗白被拿掉")
    session.redo()
    check(session.edits.count == 3, "重做：塗白回來")
    session.selection = session.edits.last?.id
    view.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                        context: nil, characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51)!)
    check(session.edits.count == 2, "Delete 鍵刪除選取的修改")

    print("7. 再點已修改的文字可以繼續改")
    session.mode = .text
    pump(0.1)
    click(center)
    typeText("8,888")
    check(session.edits.count == 2 && session.edits.contains { $0.text == "8,888" }, "同一段只有一筆修改，內容更新為 8,888")

    print("7b. 復原的粒度")
    // 重新打開已有的修改、沒改內容就送出：不能多記一筆復原，也不能清掉「重做」
    session.undo()
    check(session.canRedo && session.edits.contains { $0.text == "9,999" }, "復原回到 9,999，可以重做")
    click(center)
    typeText("9,999")
    check(session.canRedo, "沒改內容就送出，「重做」還在")
    session.redo()
    check(session.edits.contains { $0.text == "8,888" }, "重做回到 8,888")
    if let replaced = session.edits.first(where: { $0.text == "8,888" }), let added = session.edits.first(where: { $0.text == "已核准" }) {
        let size0 = replaced.fontSize, addedSize0 = added.fontSize
        func size(_ id: UUID) -> CGFloat? { session.edits.first { $0.id == id }?.fontSize }
        // 拖曳滑桿：連續調整只記一筆
        session.selection = replaced.id
        for s in [20, 21, 22] as [CGFloat] { session.updateSelected(continuous: true) { $0.fontSize = s } }
        // 換一個項目再拖：是另一筆復原
        session.selection = added.id
        session.updateSelected(continuous: true) { $0.fontSize = 30 }
        session.undo()
        check(size(added.id) == addedSize0 && size(replaced.id) == 22, "換選取後的調整各自一筆：復原只還原後一個項目")
        session.undo()
        check(size(replaced.id) == size0, "連續拖曳滑桿只記一筆：一次復原回到原字級")
        // 滑桿之後換顏色：顏色是單獨一筆
        session.selection = replaced.id
        session.updateSelected(continuous: true) { $0.fontSize = 18 }
        session.updateSelected { $0.color = PTColor(r: 1, g: 0, b: 0) }
        session.undo()
        check(size(replaced.id) == 18 && session.edits.first { $0.id == replaced.id }?.color != PTColor(r: 1, g: 0, b: 0), "滑桿之後換顏色：復原只還原顏色")
        session.undo()
        check(size(replaced.id) == size0, "再復原一次回到原字級")
    } else { check(false, "找不到要調整的修改") }

    print("8. 儲存")
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("ui-check-\(UUID().uuidString).pdf")
    defer { try? FileManager.default.removeItem(at: out) }
    check(session.validate([input]) == nil, "可以儲存（沒有擋下的原因）")
    do {
        try PTEditor.apply(session.edits, to: input, output: out)
        let text = PDFDocument(url: out)?.page(at: 0)?.string ?? ""
        check(!text.contains("1,200") && text.contains("8,888") && text.contains("已核准"), "存出的檔案內容正確")
        if let shots, let saved = PDFDocument(url: out)?.page(at: 0) {
            let box = saved.bounds(for: .mediaBox)
            if let ctx = CGContext(data: nil, width: Int(box.width * 2), height: Int(box.height * 2), bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.setFillColor(CGColor(gray: 1, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: box.width * 2, height: box.height * 2))
                ctx.scaleBy(x: 2, y: 2)
                saved.draw(with: .mediaBox, to: ctx)
                if let image = ctx.makeImage() {
                    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent("4-saved.png"))
                }
            }
        }
    } catch {
        check(false, "儲存失敗：\(error)")
    }
}

MainActor.assumeIsolated { runChecks() }

print(failures == 0 ? "\n全部通過" : "\n\(failures) 項失敗")
exit(failures == 0 ? 0 : 1)
