import AppKit
import os
import SwiftUI

private let runnerLog = Logger(subsystem: "dev.quickseemd.app", category: "quick-actions")

/// 背景轉換佇列：右鍵一鍵轉換、拖曳轉換輪盤都丟到這裡，依序執行，並在螢幕右上角顯示進度。
/// 輸出一律存在原始檔案旁邊（同名時自動加上編號，不覆蓋）。
@MainActor
final class QuickActionRunner: ObservableObject {
    static let shared = QuickActionRunner()

    struct Item: Identifiable {
        enum Status { case waiting, running, done([URL]), failed(String) }
        var isActive: Bool {
            switch status { case .waiting, .running: true; case .done, .failed: false }
        }
        let id = UUID()
        let title: String
        let symbol: String
        let tint: Color
        let files: [URL]
        let toolID: String?
        var status: Status = .waiting
        var progress: Double = 0
        var message = ""
        /// 進度到 100% 時送出的訊息（工具的總結，例如「已略過 1 個檔案」）；完成後顯示在檔名下面
        var summary = ""
    }

    @Published private(set) var items: [Item] = []
    private var jobs: [UUID: ToolJob] = [:]
    private var running: Task<Void, Never>?
    private var current: UUID?
    private var hideWork: DispatchWorkItem?

    /// 執行 QuickActionManifest 裡的動作。
    func run(actionID: String, files: [URL]) {
        guard !files.isEmpty else { return }
        guard let make = ToolRegistry.quickJob(for: actionID) else {
            enqueue(title: "找不到動作", symbol: "questionmark", tint: .gray, files: files, toolID: nil,
                    job: ToolJob { _, _ in throw ConversionError.other("這個版本的 QUICK_SEEMD 不認得動作「\(actionID)」。") })
            return
        }
        let info = QuickActionManifest.action(id: actionID)
        let tool = info.flatMap { ToolRegistry.tool(id: $0.toolID) }
        enqueue(title: info?.title ?? actionID, symbol: info?.symbol ?? tool?.symbol ?? "wand.and.stars",
                tint: tool?.tint ?? .accentColor, files: files, toolID: info?.toolID, job: make())
    }

    /// 以萬用轉換引擎把檔案轉成某個格式（拖曳輪盤用）。
    func convert(files: [URL], to format: ConversionFormat) {
        let job = ToolJob { files, context in
            var outputs: [URL] = []
            for (i, file) in files.enumerated() {
                try context.checkCancellation()
                let sub = context.segment(i, of: files.count)
                sub.progress(0, file.lastPathComponent)
                outputs += try await ConversionEngine.convert(file, to: format, outputDirectory: sub.outputDirectory(for: file),
                                                              progress: { sub.progress($0) })
            }
            return outputs
        }
        enqueue(title: "轉成 \(format.displayName)", symbol: format.category.symbol, tint: ToolPalette.teal,
                files: files, toolID: "other.convert", job: job)
    }

    func enqueue(title: String, symbol: String, tint: Color, files: [URL], toolID: String?, job: ToolJob) {
        let item = Item(title: title, symbol: symbol, tint: tint, files: files, toolID: toolID)
        jobs[item.id] = job
        items.append(item)
        trimFinished()
        QuickActionHUD.shared.show()
        hideWork?.cancel()
        startNext()
    }

    /// 只顯示一則完成訊息（拷貝、拷貝路徑這類瞬間完成的動作）。
    func notify(title: String, symbol: String, message: String) {
        var item = Item(title: title, symbol: symbol, tint: ToolPalette.slate, files: [], toolID: nil)
        item.status = .done([])
        item.progress = 1
        item.message = message
        items.append(item)
        trimFinished()
        QuickActionHUD.shared.show()
        scheduleHide()
    }

    /// 面板最多留 6 項，只移除已經結束的；等待中、執行中的移掉就再也不會執行或回報結果。
    private func trimFinished() {
        while items.count > 6, let i = items.firstIndex(where: { !$0.isActive }) { items.remove(at: i) }
    }

    func cancel(_ id: UUID) {
        if current == id { running?.cancel() }
        if let i = items.firstIndex(where: { $0.id == id }), case .waiting = items[i].status {
            items[i].status = .failed("已取消")
            jobs[id] = nil
        }
    }

    func dismiss(_ id: UUID) {
        jobs[id] = nil   // 淡出途中項目還在，等待中的不能再被啟動
        if items.allSatisfy({ $0.id == id }) {
            QuickActionHUD.shared.hide { self.items.removeAll { $0.id == id } }
        } else {
            items.removeAll { $0.id == id }
        }
    }

    private func startNext() {
        guard current == nil,
              let index = items.firstIndex(where: { if case .waiting = $0.status { return true } else { return false } }),
              let job = jobs[items[index].id] else { return }
        let id = items[index].id
        let files = items[index].files
        current = id
        items[index].status = .running
        let context = ToolContext(output: .sameAsSource) { [weak self] p, msg in
            // 主佇列是先進先出；各自開 Task 不保證順序，舊訊息可能蓋掉新的
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.update(id, progress: p, message: msg) } }
        }
        running = Task.detached(priority: .userInitiated) {
            let status: Item.Status
            do {
                status = .done(try await job.run(files, context))
            } catch {
                status = .failed(Task.isCancelled ? "已取消" : error.localizedDescription)
            }
            // 跟進度更新排在同一個佇列，才會在所有更新之後執行
            DispatchQueue.main.async { MainActor.assumeIsolated { QuickActionRunner.shared.finish(id, status) } }
        }
    }

    private func update(_ id: UUID, progress: Double, message: String?) {
        // 執行中的那一行高度固定，不用重排面板（每次重排約 4ms，進度訊息一多會拖慢整個佇列）
        guard let i = items.firstIndex(where: { $0.id == id }), case .running = items[i].status else { return }
        items[i].progress = max(items[i].progress, progress)
        if let message {
            items[i].message = message
            if progress >= 1 { items[i].summary = message }
        }
    }

    private func finish(_ id: UUID, _ status: Item.Status) {
        switch status {
        case .done(let outputs): runnerLog.notice("完成：\(outputs.map(\.lastPathComponent).joined(separator: ", "), privacy: .public)")
        case .failed(let reason): runnerLog.error("失敗：\(reason, privacy: .public)")
        default: break
        }
        if let i = items.firstIndex(where: { $0.id == id }) {
            items[i].status = status
            items[i].progress = 1
        }
        DispatchQueue.main.async { QuickActionHUD.shared.position() }
        jobs[id] = nil
        current = nil
        running = nil
        if items.contains(where: { if case .waiting = $0.status { return true } else { return false } }) {
            startNext()
        } else {
            scheduleHide()
        }
    }

    func scheduleHide() {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !QuickActionHUD.shared.isHovering else { self?.scheduleHide(); return }
            // 還有工作在跑（例如轉檔途中做了「拷貝路徑」）就不收起，進度與完成訊息才不會不見；工作結束時會再排一次
            guard !self.items.contains(where: \.isActive) else { return }
            let anyFailed = self.items.contains { if case .failed = $0.status { return true } else { return false } }
            if !anyFailed {
                // 淡出結束才清掉內容，否則面板會先變空白；淡出途中加進來的新工作不能一起清掉
                let old = Set(self.items.map(\.id))
                QuickActionHUD.shared.hide { self.items.removeAll { old.contains($0.id) } }
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 7, execute: work)
    }
}

/// 螢幕右上角的浮動進度面板（不搶焦點）。
@MainActor
final class QuickActionHUD {
    static let shared = QuickActionHUD()
    private var panel: NSPanel?
    private let fade = PanelFade()
    var isHovering = false

    func show() {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 120),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isFloatingPanel = true
            p.level = .floating
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = false
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let host = NSHostingView(rootView: QuickActionHUDView(onHover: { [weak self] in self?.isHovering = $0 })
                .environmentObject(QuickActionRunner.shared))
            host.sizingOptions = [.intrinsicContentSize]
            p.contentView = host
            panel = p
        }
        position()
        if let panel { fade.show(panel) }
        // SwiftUI 版面算好後再調一次大小
        DispatchQueue.main.async { self.position() }
    }

    func position() {
        guard let panel, let screen = NSScreen.main else { return }
        var size = panel.contentView?.intrinsicContentSize ?? .zero
        if size.width < 10 || size.height < 10 || size.width == NSView.noIntrinsicMetric {
            size = NSSize(width: 400, height: CGFloat(min(max(QuickActionRunner.shared.items.count, 1), QuickActionHUDView.maxRows + 1)) * 108 + 20)
        }
        let frame = screen.visibleFrame
        panel.contentView?.layoutSubtreeIfNeeded()
        let fitting = panel.contentView?.fittingSize ?? .zero
        if fitting.height > size.height { size.height = fitting.height }
        panel.setFrame(NSRect(x: frame.maxX - size.width - 14, y: frame.maxY - size.height - 10, width: size.width, height: size.height), display: true)
    }

    func hide(cleanup: @escaping () -> Void = {}) {
        if let panel { fade.hide(panel, cleanup: cleanup) } else { cleanup() }
    }
}

struct QuickActionHUDView: View {
    @EnvironmentObject var runner: QuickActionRunner
    var onHover: (Bool) -> Void

    /// 一次丟很多檔案時面板不能長到超出螢幕：最多顯示幾列，其餘收成一行計數
    static let maxRows = 4

    /// 依「執行中 → 失敗 → 最近完成 → 最早排隊」挑出要顯示的列，其餘只算數量；顯示時維持原本的排隊順序。
    static func visible(_ items: [QuickActionRunner.Item]) -> (shown: [QuickActionRunner.Item], waiting: Int, done: Int) {
        func key(_ e: (offset: Int, element: QuickActionRunner.Item)) -> (Int, Int) {
            switch e.element.status {
            case .running: (0, 0)
            case .failed: (1, -e.offset)
            case .done: (2, -e.offset)
            case .waiting: (3, e.offset)
            }
        }
        let keep = Set(items.enumerated().sorted { key($0) < key($1) }.prefix(maxRows).map(\.element.id))
        let hidden = items.filter { !keep.contains($0.id) }
        func isWaiting(_ i: QuickActionRunner.Item) -> Bool { if case .waiting = i.status { true } else { false } }
        return (items.filter { keep.contains($0.id) }, hidden.filter(isWaiting).count, hidden.filter { !isWaiting($0) }.count)
    }

    var body: some View {
        let v = Self.visible(runner.items)
        VStack(spacing: 8) {
            ForEach(v.shown) { item in
                QuickActionRow(item: item)
            }
            if v.waiting + v.done > 0 {
                Text([v.waiting > 0 ? "還有 \(v.waiting) 個排隊中" : nil, v.done > 0 ? "另有 \(v.done) 個已完成" : nil]
                        .compactMap { $0 }.joined(separator: "・"))
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.regularMaterial))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
            }
        }
        .padding(10)
        .frame(width: 400)
        .onHover(perform: onHover)
        .respectsReducedMotion()
        .onChange(of: runner.items.count) { _, _ in
            DispatchQueue.main.async { QuickActionHUD.shared.position() }
        }
    }
}

private struct QuickActionRow: View {
    let item: QuickActionRunner.Item
    @EnvironmentObject var runner: QuickActionRunner

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(item.tint)
                Image(systemName: item.symbol).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
            }
            .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(item.title).font(.body.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 4)
                    Button { runner.dismiss(item.id) } label: { Image(systemName: "xmark").font(.caption.weight(.bold)) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
                switch item.status {
                case .waiting:
                    Text("等待中：\(fileSummary)").font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                case .running:
                    ProgressView(value: item.progress).progressViewStyle(.linear).tint(item.tint)
                    HStack {
                        Text(item.message.isEmpty ? fileSummary : item.message).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("取消") { runner.cancel(item.id) }.buttonStyle(.plain).foregroundStyle(item.tint)
                    }
                    .font(.callout).foregroundStyle(.secondary)
                case .done(let outputs) where outputs.isEmpty:
                    Label(item.message.isEmpty ? "完成" : item.message, systemImage: "checkmark.circle.fill")
                        .font(.callout).foregroundStyle(.green).lineLimit(2)
                case .done(let outputs):
                    Label(outputs.count == 1 ? outputs[0].lastPathComponent : "完成 \(outputs.count) 個檔案", systemImage: "checkmark.circle.fill")
                        .font(.callout).foregroundStyle(.green).lineLimit(1).truncationMode(.middle)
                    if !item.summary.isEmpty {
                        Text(item.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    }
                    HStack(spacing: 12) {
                        Button("在 Finder 中顯示") { NSWorkspace.shared.activateFileViewerSelecting(outputs) }
                        if outputs.count <= 3 { Button("開啟") { outputs.forEach { NSWorkspace.shared.open($0) } } }
                    }
                    .buttonStyle(.plain).font(.callout.weight(.semibold)).foregroundStyle(item.tint)
                case .failed(let reason):
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.orange).lineLimit(3)
                    if let toolID = item.toolID, ToolRegistry.tool(id: toolID) != nil {
                        Button("在 QUICK_SEEMD 中調整選項…") {
                            AppState.shared.openFromOutside(toolID: toolID, files: item.files)
                        }
                        .buttonStyle(.plain).font(.callout.weight(.semibold)).foregroundStyle(item.tint)
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
    }

    private var fileSummary: String {
        item.files.count == 1 ? item.files[0].lastPathComponent : "\(item.files.count) 個檔案"
    }
}
