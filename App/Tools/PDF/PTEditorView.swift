import AppKit
import Combine
import PDFKit
import SwiftUI

// MARK: - 工具定義

extension PDFToolCatalog {
    static let edit = ToolDefinition(
        id: "pdf.edit",
        category: .pdf,
        title: "編輯 PDF",
        subtitle: "直接修改 PDF 上的文字、加上新文字，或塗白遮蓋內容。被改掉、塗白的原文字會從檔案中真正刪除。",
        symbol: "character.cursor.ibeam",
        badge: "PDF",
        inputTypes: [.pdf],
        inputLabel: "PDF 檔案",
        allowsMultiple: false,
        actionTitle: "儲存修改",
        keywords: ["edit", "text", "modify", "whiteout", "修改", "改字", "編輯文字", "塗白", "新增文字"],
        makeSession: { PTEditSession() }
    )
}

// MARK: - 工作階段

final class PTEditSession: PTSession {
    enum Mode: String, CaseIterable, Identifiable {
        case text, add, whiteout
        var id: String { rawValue }
        var title: String {
            switch self {
            case .text: return "編輯文字"
            case .add: return "新增文字"
            case .whiteout: return "塗白"
            }
        }
        var systemImage: String {
            switch self {
            case .text: return "character.cursor.ibeam"
            case .add: return "plus.square"
            case .whiteout: return "rectangle.fill"
            }
        }
        var hint: String {
            switch self {
            case .text: return "移到文字上會標出可以編輯的範圍，點一下直接修改，按 Return 完成、Esc 取消。"
            case .add: return "在頁面上任一處點一下，輸入要新增的文字。"
            case .whiteout: return "拖曳框出要遮蓋的範圍。範圍內的文字會從檔案中刪除，圖片與線條會被白色蓋住。"
            }
        }
    }

    @Published var mode: Mode = .text
    @Published private(set) var document: PDFDocument?
    @Published private(set) var file: URL?
    @Published private(set) var edits: [PTTextEdit] = []
    @Published var selection: UUID? {
        // 換了選取的項目，接下來的屬性調整是另一個項目的，不能併進上一筆復原
        didSet { if selection != oldValue { lastChangeWasProperty = false } }
    }
    @Published private(set) var loadError: String?
    @Published private(set) var hasSignature = false
    /// 正在頁面上就地輸入文字（這時 ⌘Z 給文字框自己用）
    @Published var isEditingText = false
    private var undoStack: [[PTTextEdit]] = []
    private var redoStack: [[PTTextEdit]] = []
    private var scans: [Int: PTPageScan] = [:]
    private var segmentCache: [Int: [PTTextSegment]] = [:]

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var selectedEdit: PTTextEdit? { edits.first { $0.id == selection } }

    override func filesDidChange(_ files: [URL]) {
        super.filesDidChange(files)
        let url = files.first
        guard url != file else { return }
        file = url
        edits = []
        undoStack = []
        redoStack = []
        selection = nil
        scans = [:]
        segmentCache = [:]
        loadError = nil
        hasSignature = false
        document = nil
        guard let url, lockedNames.isEmpty else { return }
        guard let doc = PDFDocument(url: url) else {
            loadError = "無法開啟這個 PDF。"
            return
        }
        document = doc
        hasSignature = (0..<doc.pageCount).contains { i in
            doc.page(at: i)?.annotations.contains { $0.widgetFieldType == .signature } ?? false
        }
    }

    override func validate(_ files: [URL]) -> String? {
        if let reason = super.validate(files) { return reason }
        if let loadError { return loadError }
        if edits.isEmpty { return "還沒有任何修改" }
        return nil
    }

    override var actionTitleOverride: String? { edits.isEmpty ? nil : "儲存 \(edits.count) 處修改" }

    override func optionsView() -> AnyView { AnyView(PTEditOptionsView(session: self)) }

    override func customFilesView(files: Binding<[URL]>) -> AnyView? {
        AnyView(PTEditorWorkspace(session: self) { files.wrappedValue = [] })
    }

    override func makeJob() -> ToolJob {
        let edits = edits
        return .perFile { file, context in
            let tmp = try context.makeWorkDirectory().appendingPathComponent("edited.pdf")
            try PTEditor.apply(edits, to: file, output: tmp) { context.progress($0 * 0.95, "儲存修改…") }
            return [try context.deliver(tmp, as: context.outputName(for: file, tag: "已編輯", ext: "pdf"), for: file)]
        }
    }

    // MARK: 頁面文字

    func scan(page index: Int) -> PTPageScan? {
        if let s = scans[index] { return s }
        guard let pdfPage = document?.page(at: index), let page = pdfPage.pageRef else { return nil }
        let s: PTPageScan
        do {
            s = try PTTextScanner.scan(page)
        } catch {
            // 解析失敗不能靜默變成「沒有文字」：整頁標成無法編輯，滑過時顯示原因（新增文字、塗白仍可用，存檔時會再檢查）
            let reason = "這一頁的內容無法解析（\(error.localizedDescription)）"
            s = PTPageScan(operations: [], content: Data(), glyphs: [],
                           opaque: [PTOpaqueText(op: 0, bounds: pdfPage.bounds(for: .mediaBox), reason: reason)], markedSpans: [])
        }
        scans[index] = s
        return s
    }

    func segments(page index: Int) -> [PTTextSegment] {
        if let s = segmentCache[index] { return s }
        let s = scan(page: index)?.segments() ?? []
        segmentCache[index] = s
        return s
    }

    func text(of segment: PTTextSegment, page index: Int) -> String {
        guard let page = document?.page(at: index) else { return "" }
        // 稍微內縮，避免選到上下行
        let rect = segment.rect.insetBy(dx: min(1, segment.rect.width / 4), dy: segment.rect.height * 0.15)
        return (page.selection(for: rect)?.string ?? "").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
    }

    func opaque(at point: CGPoint, page index: Int) -> PTOpaqueText? {
        scan(page: index)?.opaque.first { $0.bounds.contains(point) }
    }

    /// 原文字已經被修改過的段落（避免同一段重複建立修改）。
    func edit(for segment: PTTextSegment, page index: Int) -> PTTextEdit? {
        let keys = segment.keys
        return edits.first { edit in
            guard edit.page == index, case .replace(let k, _) = edit.kind else { return false }
            return !k.isDisjoint(with: keys)
        }
    }

    func makeReplace(_ segment: PTTextSegment, page index: Int) -> PTTextEdit {
        let original = text(of: segment, page: index)
        var e = PTTextEdit(page: index, kind: .replace(keys: segment.keys, original: original), rect: segment.rect)
        e.text = original
        e.origin = segment.origin
        e.fontSize = (segment.size * 10).rounded() / 10
        e.color = segment.fill
        e.fontName = segment.font?.baseName
        e.bold = segment.font?.bold ?? false
        e.italic = segment.font?.italic ?? false
        e.serif = segment.font?.serif ?? false
        return e
    }

    // MARK: 修改（可復原）

    private func record() {
        lastChangeWasProperty = false
        undoStack.append(edits)
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack = []
        objectWillChange.send()
    }

    func upsert(_ edit: PTTextEdit) {
        record()
        if let i = edits.firstIndex(where: { $0.id == edit.id }) { edits[i] = edit } else { edits.append(edit) }
        selection = edit.id
    }

    func remove(_ id: UUID) {
        guard edits.contains(where: { $0.id == id }) else { return }
        record()
        edits.removeAll { $0.id == id }
        if selection == id { selection = nil }
    }

    /// 右側面板修改選取項目的屬性。`continuous`（拖曳滑桿）時連續的調整只記一次復原；
    /// 換顏色、粗體這類單次動作每次都記一筆，也不會併進前面的滑桿調整。
    func updateSelected(continuous: Bool = false, _ change: (inout PTTextEdit) -> Void) {
        guard let i = edits.firstIndex(where: { $0.id == selection }) else { return }
        var e = edits[i]
        change(&e)
        guard e != edits[i] else { return }
        if !(continuous && lastChangeWasProperty) { record() }
        lastChangeWasProperty = continuous
        edits[i] = e
    }
    private var lastChangeWasProperty = false

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(edits)
        edits = previous
        if let s = selection, !edits.contains(where: { $0.id == s }) { selection = nil }
        lastChangeWasProperty = false
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(edits)
        edits = next
        lastChangeWasProperty = false
    }
}

// MARK: - 工作區（頁面＋工具列）

private struct PTEditorWorkspace: View {
    @ObservedObject var session: PTEditSession
    var onRemove: () -> Void
    @Environment(\.toolTint) private var tint

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("", selection: $session.mode) {
                    ForEach(PTEditSession.Mode.allCases) { m in Label(m.title, systemImage: m.systemImage).tag(m) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Button { session.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                    .disabled(!session.canUndo || session.isEditingText).help("復原")
                    .keyboardShortcut("z", modifiers: .command)
                Button { session.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                    .disabled(!session.canRedo || session.isEditingText).help("重做")
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                Spacer()
                if let name = session.file?.lastPathComponent {
                    Text(name).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Button(role: .destructive, action: onRemove) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("換一個檔案")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()
            if let error = session.loadError {
                ContentUnavailableView(error, systemImage: "exclamationmark.triangle")
            } else if session.document != nil {
                PTEditCanvas(session: session, tint: NSColor(tint))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// MARK: - 頁面畫布（PDFKit）

private struct PTEditCanvas: NSViewRepresentable {
    @ObservedObject var session: PTEditSession
    let tint: NSColor

    func makeNSView(context: Context) -> PTEditPDFView {
        let view = PTEditPDFView()
        view.session = session
        view.tint = tint
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.backgroundColor = .underPageBackgroundColor
        view.document = session.document
        view.observe()
        return view
    }

    func updateNSView(_ view: PTEditPDFView, context: Context) {
        view.tint = tint
        if view.document !== session.document { view.document = session.document }
        view.refreshAnnotations()
    }
}

/// 只在畫面上預覽的註解：不會寫進檔案（存檔時另外處理）。
private final class PTPreviewAnnotation: PDFAnnotation {
    enum Style { case edit(PTTextEdit, selected: Bool), hover(editable: Bool), dragging }
    let style: Style
    let tint: NSColor

    init(bounds: CGRect, style: Style, tint: NSColor) {
        self.style = style
        self.tint = tint
        super.init(bounds: bounds, forType: .ink, withProperties: nil)
        shouldPrint = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        switch style {
        case .edit(let edit, let selected):
            PTEditRenderer.draw(edit, in: context, coverOriginal: true)
            if selected {
                context.setStrokeColor(tint.cgColor)
                context.setLineWidth(1)
                context.setLineDash(phase: 0, lengths: [3, 2])
                context.stroke(edit.frame.insetBy(dx: -2, dy: -2))
            }
        case .hover(let editable):
            let color = editable ? tint : NSColor.systemRed
            context.setFillColor(color.withAlphaComponent(0.12).cgColor)
            context.fill(bounds)
            context.setStrokeColor(color.withAlphaComponent(0.8).cgColor)
            context.setLineWidth(0.8)
            context.stroke(bounds)
        case .dragging:
            context.setFillColor(NSColor.white.withAlphaComponent(0.85).cgColor)
            context.fill(bounds)
            context.setStrokeColor(tint.cgColor)
            context.setLineDash(phase: 0, lengths: [4, 3])
            context.stroke(bounds)
        }
    }
}

@MainActor
final class PTEditPDFView: PDFView, NSTextFieldDelegate {
    weak var session: PTEditSession?
    var tint: NSColor = .controlAccentColor
    private var previews: [PTPreviewAnnotation] = []
    private var hover: PTPreviewAnnotation?
    private var dragStart: (page: PDFPage, point: CGPoint)?
    private var dragPreview: PTPreviewAnnotation?
    private var field: NSTextField?
    private var editing: (edit: PTTextEdit, isNew: Bool, page: PDFPage)?
    private var cancellables: Set<AnyCancellable> = []
    private var lastSignature = ""

    func observe() {
        guard let session else { return }
        session.$edits.combineLatest(session.$selection)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in self?.refreshAnnotations() }
            .store(in: &cancellables)
        session.$mode
            .sink { [weak self] _ in self?.endEditing(commit: true); self?.clearHover() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .PDFViewScaleChanged, object: self)
            .sink { [weak self] _ in self?.endEditing(commit: true) }
            .store(in: &cancellables)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self && area.userInfo?["pt"] != nil { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
                                       owner: self, userInfo: ["pt": true]))
    }

    override func scrollWheel(with event: NSEvent) {
        endEditing(commit: true)
        super.scrollWheel(with: event)
    }

    // MARK: 預覽註解

    func refreshAnnotations() {
        guard let session, let document else { return }
        let signature = session.edits.map { "\($0.id)\($0.text)\($0.fontSize)\($0.color.r)\($0.color.g)\($0.color.b)\($0.bold)\($0.rect)\($0.origin)" }.joined()
            + (session.selection?.uuidString ?? "") + (editing?.edit.id.uuidString ?? "")
        guard signature != lastSignature else { return }
        lastSignature = signature
        for a in previews { a.page?.removeAnnotation(a) }
        previews = []
        for edit in session.edits {
            // 編輯中的那一筆由文字框顯示
            if edit.id == editing?.edit.id { continue }
            guard let page = document.page(at: edit.page) else { continue }
            let a = PTPreviewAnnotation(bounds: edit.frame.union(edit.rect).insetBy(dx: -3, dy: -3),
                                        style: .edit(edit, selected: edit.id == session.selection), tint: tint)
            page.addAnnotation(a)
            previews.append(a)
        }
    }

    private func clearHover() {
        if let hover { hover.page?.removeAnnotation(hover) }
        hover = nil
        toolTip = nil
    }

    // MARK: 滑鼠

    private func locate(_ event: NSEvent) -> (page: PDFPage, index: Int, point: CGPoint)? {
        let p = convert(event.locationInWindow, from: nil)
        guard let page = page(for: p, nearest: false), let document else { return nil }
        return (page, document.index(for: page), convert(p, to: page))
    }

    private func segment(at point: CGPoint, page index: Int) -> PTTextSegment? {
        session?.segments(page: index).first { $0.rect.insetBy(dx: -2, dy: -2).contains(point) }
    }

    private func existingEdit(at point: CGPoint, page index: Int) -> PTTextEdit? {
        session?.edits.last { $0.page == index && $0.frame.insetBy(dx: -2, dy: -2).contains(point) }
    }

    override func mouseMoved(with event: NSEvent) {
        guard let session, field == nil, let hit = locate(event) else { clearHover(); return }
        switch session.mode {
        case .text:
            if existingEdit(at: hit.point, page: hit.index) != nil {
                clearHover()
                NSCursor.pointingHand.set()
            } else if let seg = segment(at: hit.point, page: hit.index) {
                showHover(seg.rect, editable: seg.editable, page: hit.page)
                toolTip = seg.editable ? nil
                    : hit.page.rotation != 0 ? "旋轉過的頁面暫不支援修改原文字（可以新增文字或塗白）" : "旋轉的文字暫不支援編輯"
                NSCursor.iBeam.set()
            } else if let blocked = session.opaque(at: hit.point, page: hit.index) {
                showHover(blocked.bounds, editable: false, page: hit.page)
                toolTip = "無法編輯：\(blocked.reason)"
                NSCursor.operationNotAllowed.set()
            } else {
                clearHover()
                NSCursor.arrow.set()
            }
        case .add:
            clearHover()
            NSCursor.iBeam.set()
        case .whiteout:
            clearHover()
            NSCursor.crosshair.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        clearHover()
        super.mouseExited(with: event)
    }

    private func showHover(_ rect: CGRect, editable: Bool, page: PDFPage) {
        if let hover, hover.page === page, hover.bounds == rect.insetBy(dx: -1.5, dy: -1.5) { return }
        clearHover()
        let a = PTPreviewAnnotation(bounds: rect.insetBy(dx: -1.5, dy: -1.5), style: .hover(editable: editable), tint: tint)
        page.addAnnotation(a)
        hover = a
    }

    override func mouseDown(with event: NSEvent) {
        guard let session else { return super.mouseDown(with: event) }
        endEditing(commit: true)
        window?.makeFirstResponder(self)
        guard let hit = locate(event) else { session.selection = nil; return }
        switch session.mode {
        case .text:
            if let existing = existingEdit(at: hit.point, page: hit.index) {
                session.selection = existing.id
                if existing.kind != .whiteout { beginEditing(existing, isNew: false, page: hit.page) }
            } else if let seg = segment(at: hit.point, page: hit.index) {
                guard seg.editable else { NSSound.beep(); return }
                if let already = session.edit(for: seg, page: hit.index) {
                    beginEditing(already, isNew: false, page: hit.page)
                } else {
                    beginEditing(session.makeReplace(seg, page: hit.index), isNew: true, page: hit.page)
                }
            } else {
                session.selection = nil
            }
        case .add:
            if let existing = existingEdit(at: hit.point, page: hit.index), existing.kind == .add {
                session.selection = existing.id
                beginEditing(existing, isNew: false, page: hit.page)
                return
            }
            var e = PTTextEdit(page: hit.index, kind: .add, rect: .zero)
            let size = session.edits.last(where: { $0.kind == .add })?.fontSize ?? 12
            e.fontSize = size
            e.rotation = hit.page.rotation
            // 基線放在點擊位置稍下方（依畫面方向）
            let down = CGPoint(x: 0, y: -size * 0.35).applying(CGAffineTransform(rotationAngle: CGFloat(e.rotation) * .pi / 180))
            e.origin = CGPoint(x: hit.point.x + down.x, y: hit.point.y + down.y)
            beginEditing(e, isNew: true, page: hit.page)
        case .whiteout:
            if let existing = existingEdit(at: hit.point, page: hit.index), existing.kind == .whiteout {
                session.selection = existing.id
                return
            }
            dragStart = (hit.page, hit.point)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return super.mouseDragged(with: event) }
        let p = convert(convert(event.locationInWindow, from: nil), to: start.page)
        let rect = CGRect(x: min(p.x, start.point.x), y: min(p.y, start.point.y),
                          width: abs(p.x - start.point.x), height: abs(p.y - start.point.y))
            .intersection(start.page.bounds(for: .mediaBox))
        if let dragPreview { dragPreview.page?.removeAnnotation(dragPreview) }
        let a = PTPreviewAnnotation(bounds: rect, style: .dragging, tint: tint)
        start.page.addAnnotation(a)
        dragPreview = a
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = dragStart, let session, let document else { return super.mouseUp(with: event) }
        dragStart = nil
        let rect = dragPreview?.bounds ?? .zero
        if let dragPreview { dragPreview.page?.removeAnnotation(dragPreview) }
        dragPreview = nil
        guard rect.width >= 3, rect.height >= 3 else { return }
        session.upsert(PTTextEdit(page: document.index(for: start.page), kind: .whiteout, rect: rect))
    }

    override func keyDown(with event: NSEvent) {
        // Delete 鍵刪除選取的修改
        if field == nil, let id = session?.selection, event.keyCode == 51 || event.keyCode == 117 {
            session?.remove(id)
            return
        }
        super.keyDown(with: event)
    }

    // MARK: 就地編輯

    private func beginEditing(_ edit: PTTextEdit, isNew: Bool, page: PDFPage) {
        clearHover()
        editing = (edit, isNew, page)
        lastSignature = ""
        refreshAnnotations()
        var placeholder = edit
        if placeholder.text.isEmpty { placeholder.text = "新增文字" }
        let frame = edit.kind == .add ? PTEditRenderer.textFrame(placeholder) : edit.frame.union(edit.rect)
        var viewRect = convert(frame, from: page).insetBy(dx: -4, dy: -3)
        viewRect.size.width = max(viewRect.width + 60, 140)
        let f = NSTextField(frame: viewRect)
        f.stringValue = edit.text
        f.font = PTEditRenderer.font(for: edit) as NSFont
        f.font = NSFont(descriptor: f.font!.fontDescriptor, size: max(edit.fontSize * scaleFactor, 9))
        f.textColor = NSColor(cgColor: edit.color.cgColor)
        f.backgroundColor = .white
        f.drawsBackground = true
        f.isBordered = true
        f.focusRingType = .exterior
        f.delegate = self
        f.cell?.usesSingleLineMode = true
        f.cell?.isScrollable = true
        addSubview(f)
        field = f
        session?.isEditingText = true
        window?.makeFirstResponder(f)
        f.currentEditor()?.selectAll(nil)
    }

    func endEditing(commit: Bool) {
        guard let field, let editing, let session else { return }
        self.field = nil
        self.editing = nil
        session.isEditingText = false
        let text = field.stringValue
        field.removeFromSuperview()
        lastSignature = ""
        defer { refreshAnnotations() }
        guard commit else { return }
        var e = editing.edit
        e.text = text
        switch e.kind {
        case .replace(_, let original):
            if editing.isNew && text == original { return }  // 沒有改
            // 重新打開已有的修改、沒改內容就離開：不記復原，也不清掉「重做」
            if !editing.isNew, session.edits.first(where: { $0.id == e.id })?.text == text { return }
            session.upsert(e)
        case .add:
            if text.trimmingCharacters(in: .whitespaces).isEmpty {
                if !editing.isNew { session.remove(e.id) }
                return
            }
            if !editing.isNew, session.edits.first(where: { $0.id == e.id })?.text == text { return }
            session.upsert(e)
        case .whiteout:
            break
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) { endEditing(commit: true); return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) { endEditing(commit: false); return true }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        endEditing(commit: true)
    }
}

// MARK: - 右側面板

private struct PTEditOptionsView: View {
    @ObservedObject var session: PTEditSession

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            OptionGroup(title: "工具", systemImage: "hand.point.up.left") {
                Picker("", selection: $session.mode) {
                    ForEach(PTEditSession.Mode.allCases) { m in Label(m.title, systemImage: m.systemImage).tag(m) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                OptionNote(text: session.mode.hint)
            }

            if let edit = session.selectedEdit, edit.kind != .whiteout {
                OptionGroup(title: "選取的文字", systemImage: "textformat") {
                    OptionSlider(title: "字級", value: Binding(
                        get: { Double(edit.fontSize) },
                        set: { v in session.updateSelected(continuous: true) { $0.fontSize = CGFloat(v) } }
                    ), range: 6...72, step: 0.5, format: { String(format: "%.1f pt", $0) })
                    HStack(spacing: 10) {
                        ForEach(PTEditColor.allCases) { c in
                            Button { session.updateSelected { $0.color = c.color } } label: {
                                Circle().fill(Color(cgColor: c.color.cgColor)).frame(width: 22, height: 22)
                                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.2)))
                                    .overlay(Circle().strokeBorder(edit.color == c.color ? Color.accentColor : .clear, lineWidth: 2).padding(-3))
                            }
                            .buttonStyle(.plain)
                            .help(c.title)
                        }
                    }
                    Toggle("粗體", isOn: Binding(get: { edit.bold }, set: { v in session.updateSelected { $0.bold = v; $0.fontName = nil } }))
                    if edit.fontName != nil {
                        OptionNote(text: "沿用原文字的字型「\(edit.fontName ?? "")」；這台 Mac 沒有安裝時，會改用外觀最接近的系統字型。")
                    }
                    Button(role: .destructive) { if let id = session.selection { session.remove(id) } } label: {
                        Label(edit.isReplace ? "還原這段文字" : "刪除這段文字", systemImage: "trash")
                    }
                }
            } else if let edit = session.selectedEdit {
                OptionGroup(title: "選取的塗白範圍", systemImage: "rectangle.fill") {
                    Text(String(format: "第 %d 頁，%.0f × %.0f pt", edit.page + 1, edit.rect.width, edit.rect.height)).font(.callout)
                    Button(role: .destructive) { session.remove(edit.id) } label: { Label("移除塗白", systemImage: "trash") }
                }
            }

            OptionGroup(title: session.edits.isEmpty ? "修改" : "修改（\(session.edits.count)）", systemImage: "list.bullet") {
                if session.edits.isEmpty {
                    Text("還沒有修改").font(.callout).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(session.edits) { edit in
                            Button { session.selection = edit.id } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: icon(edit)).frame(width: 16).foregroundStyle(.secondary)
                                    Text(summary(edit)).lineLimit(1).truncationMode(.tail)
                                    Spacer()
                                    Text("第 \(edit.page + 1) 頁").font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 4).padding(.horizontal, 6)
                                .background(RoundedRectangle(cornerRadius: 6).fill(edit.id == session.selection ? Color.accentColor.opacity(0.15) : .clear))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if session.hasSignature {
                OptionNote(text: "這份 PDF 有數位簽章，儲存修改後簽章會失效。", systemImage: "exclamationmark.triangle")
            }
            OptionNote(text: "存成新檔「原檔名-已編輯.pdf」，不會覆蓋原檔。被修改或塗白的原文字會從檔案中刪除，複製、搜尋都找不到；改成較長的文字時，後面的內容不會自動往後排。")
        }
    }

    private func icon(_ e: PTTextEdit) -> String {
        switch e.kind {
        case .replace: return "character.cursor.ibeam"
        case .add: return "plus.square"
        case .whiteout: return "rectangle.fill"
        }
    }

    private func summary(_ e: PTTextEdit) -> String {
        switch e.kind {
        case .replace(_, let original): return e.text.isEmpty ? "刪除「\(original)」" : "「\(original)」→「\(e.text)」"
        case .add: return "新增「\(e.text)」"
        case .whiteout: return "塗白"
        }
    }
}

private enum PTEditColor: String, CaseIterable, Identifiable {
    case black, gray, red, blue, green
    var id: String { rawValue }
    var title: String {
        switch self {
        case .black: return "黑色"
        case .gray: return "灰色"
        case .red: return "紅色"
        case .blue: return "藍色"
        case .green: return "綠色"
        }
    }
    var color: PTColor {
        switch self {
        case .black: return .black
        case .gray: return PTColor(r: 0.4, g: 0.4, b: 0.4)
        case .red: return PTColor(r: 0.85, g: 0.15, b: 0.15)
        case .blue: return PTColor(r: 0.1, g: 0.3, b: 0.8)
        case .green: return PTColor(r: 0.1, g: 0.55, b: 0.25)
        }
    }
}
