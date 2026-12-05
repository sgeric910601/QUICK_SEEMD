import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 拖曳轉換輪盤：
/// 從 Finder、桌面或任何 App 拖著檔案時「點一下」按鍵 → 游標旁出現輪盤，放開按鍵輪盤仍會留著；
/// 預設 Shift＝轉換、Command＝工具、Control＝動作；拖曳中點另一個鍵即可切換輪盤，按 Esc 取消。
/// 把檔案放到想要的項目上就開始處理，結果存在原檔旁邊；放在中間則打開 QUICK_SEEMD。
@MainActor
final class DragWheelController {
    static let shared = DragWheelController()

    enum Mode: String, CaseIterable {
        case convert, tools, actions

        var title: String {
            switch self {
            case .convert: return "轉換"
            case .tools: return "工具"
            case .actions: return "動作"
            }
        }

        var defaultKey: WheelKey {
            switch self {
            case .convert: return .shift
            case .tools: return .command
            case .actions: return .control
            }
        }

        var keySetting: String { "Wheel.key.\(rawValue)" }

        /// 目前設定的觸發按鍵
        var key: WheelKey {
            get { WheelKey(rawValue: UserDefaults.standard.string(forKey: keySetting) ?? "") ?? defaultKey }
            nonmutating set { UserDefaults.standard.set(newValue.rawValue, forKey: keySetting) }
        }
    }

    static let enabledKey = "Wheel.enabled"
    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey); newValue ? shared.start() : shared.stop() }
    }

    private var monitors: [Any] = []
    private var dragCountAtMouseDown = 0
    private var panel: NSPanel?
    private var poll: Timer?
    private var dragFiles: [URL] = []
    private var previousFlags: NSEvent.ModifierFlags = []
    private var cancelledThisDrag = false
    fileprivate var hideToken = 0
    let model = WheelModel()

    func start() {
        stop()
        guard Self.isEnabled else { return }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown, handler: { _ in
            MainActor.assumeIsolated { DragWheelController.shared.mouseDown() }
        }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged, handler: { _ in
            MainActor.assumeIsolated { DragWheelController.shared.dragged() }
        }) { monitors.append(m) }
    }

    func stop() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        endDrag()
    }

    private func mouseDown() {
        dragCountAtMouseDown = NSPasteboard(name: .drag).changeCount
        cancelledThisDrag = false
    }

    /// 偵測到「有檔案正在被拖曳」後開始追蹤按鍵；拖曳中按鍵沒有滑鼠移動也偵測得到。
    private func dragged() {
        guard poll == nil else { return }
        let pb = NSPasteboard(name: .drag)
        guard pb.changeCount != dragCountAtMouseDown else { return }
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else { return }
        dragFiles = urls
        previousFlags = []
        poll = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { _ in
            MainActor.assumeIsolated { DragWheelController.shared.tick() }
        }
        tick()
    }

    private func tick() {
        // 放開滑鼠：拖曳結束
        if NSEvent.pressedMouseButtons & 1 == 0 {
            poll?.invalidate()
            poll = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { DragWheelController.shared.hideIfDragEnded() }
            return
        }
        // Esc：取消輪盤（這次拖曳不再自動開啟，除非再點一次按鍵）
        if CGEventSource.keyState(.combinedSessionState, key: 0x35) {
            if panel?.isVisible == true { hide() }
            cancelledThisDrag = true
        }
        let flags = NSEvent.modifierFlags.intersection([.shift, .command, .control, .option])
        let pressed = flags.subtracting(previousFlags)   // 這一瞬間「剛按下」的鍵
        previousFlags = flags
        guard !pressed.isEmpty else { return }
        // 依設定找出對應的輪盤（同時按了好幾個鍵時，取第一個符合的）
        guard let mode = Mode.allCases.first(where: { pressed.contains($0.key.flag) }) else { return }
        cancelledThisDrag = false
        if panel?.isVisible == true {
            if model.mode != mode {
                model.configure(files: model.files, mode: mode)
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            }
        } else {
            show(files: dragFiles, mode: mode, at: NSEvent.mouseLocation)
        }
    }

    private func hideIfDragEnded() {
        if NSEvent.pressedMouseButtons & 1 == 0 { endDrag() }
    }

    private func endDrag() {
        poll?.invalidate()
        poll = nil
        dragFiles = []
        hide()
    }

    func show(files: [URL], mode: Mode, at point: NSPoint) {
        model.configure(files: files, mode: mode)
        let size = WheelModel.diameter + 40
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: size, height: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isFloatingPanel = true
            p.level = .popUpMenu
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = false
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            let container = NSView(frame: NSRect(x: 0, y: 0, width: size, height: size))
            let host = NSHostingView(rootView: WheelView(model: model))
            host.frame = container.bounds
            host.autoresizingMask = [.width, .height]
            let drop = WheelDropView(frame: container.bounds, model: model)
            drop.autoresizingMask = [.width, .height]
            container.addSubview(host)
            container.addSubview(drop)
            p.contentView = container
            panel = p
        }
        var origin = NSPoint(x: point.x - size / 2, y: point.y - size / 2)
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) {
            let f = screen.visibleFrame
            origin.x = min(max(origin.x, f.minX), f.maxX - size)
            origin.y = min(max(origin.y, f.minY), f.maxY - size)
        }
        hideToken &+= 1   // 取消還在淡出的隱藏，避免它把剛叫出來的輪盤關掉
        panel?.setFrame(NSRect(origin: origin, size: NSSize(width: size, height: size)), display: true)
        panel?.alphaValue = 0
        panel?.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            panel?.animator().alphaValue = 1
        }
    }

    func hide() {
        model.hovered = nil
        model.centerHovered = false
        model.appeared = false
        guard let panel, panel.isVisible else { return }
        hideToken &+= 1
        let token = hideToken
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.13
            panel.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                let c = DragWheelController.shared
                if c.hideToken == token { c.panel?.orderOut(nil) }
            }
        })
    }

    /// 放到某一格。
    func perform(_ segment: WheelSegment, files: [URL]) {
        switch segment.action {
        case .quick(let id): QuickActionRunner.shared.run(actionID: id, files: files)
        case .format(let format): QuickActionRunner.shared.convert(files: files, to: format)
        case .fileAction(let action): WheelFileActions.perform(action, files: files)
        case .openApp: AppState.shared.receiveFromOutside(files)
        }
        hide()
    }
}

/// 可用來叫出輪盤的按鍵
enum WheelKey: String, CaseIterable, Identifiable {
    case shift, command, control, option
    var id: String { rawValue }
    var flag: NSEvent.ModifierFlags {
        switch self {
        case .shift: return .shift
        case .command: return .command
        case .control: return .control
        case .option: return .option
        }
    }
    var symbol: String {
        switch self {
        case .shift: return "⇧"
        case .command: return "⌘"
        case .control: return "⌃"
        case .option: return "⌥"
        }
    }
    var title: String {
        switch self {
        case .shift: return "⇧ Shift"
        case .command: return "⌘ Command"
        case .control: return "⌃ Control"
        case .option: return "⌥ Option"
        }
    }
}

struct WheelSegment: Identifiable {
    enum Action {
        case quick(String)
        case format(ConversionFormat)
        case fileAction(WheelFileAction)
        case openApp
    }
    let id: String
    let title: String
    let subtitle: String?
    let symbol: String
    let tint: Color
    let action: Action
}

@MainActor
final class WheelModel: ObservableObject {
    static let diameter: CGFloat = 400
    static let innerRadius: CGFloat = 68
    static let outerRadius: CGFloat = 196

    @Published var files: [URL] = []
    @Published var mode: DragWheelController.Mode = .convert
    @Published var segments: [WheelSegment] = []
    @Published var hovered: Int?
    @Published var centerHovered = false
    @Published var appeared = false
    /// 展開的起點（角度，0° 在正上方）：切換輪盤時從游標原本停的方向往兩側展開，第一次開啟從正上方開始。
    /// 存角度而不是格子編號：新舊輪盤格數不同，同一個編號會落在不同方向。
    @Published var originAngle = 0.0

    /// 角度落在 count 格輪盤的哪一格。
    nonisolated static func nearestIndex(angle: Double, count: Int) -> Int {
        let n = max(count, 1)
        return Int((angle / (360 / Double(n))).rounded()) % n
    }

    func configure(files: [URL], mode: DragWheelController.Mode) {
        self.files = files
        self.mode = mode
        originAngle = hovered.map { Double($0) * 360 / Double(max(segments.count, 1)) } ?? 0
        hovered = nil
        segments = WheelCatalog.segments(for: files, mode: mode)
        // 先畫出收合的狀態，下一個畫面更新才展開，切換輪盤時也會重播一次展開動畫
        appeared = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            MainActor.assumeIsolated { self?.appeared = true }
        }
    }

    /// 由相對中心點的位置算出是哪一格（nil 代表中心或外圍）。
    func segmentIndex(dx: CGFloat, dy: CGFloat) -> Int? {
        let r = sqrt(dx * dx + dy * dy)
        guard r >= Self.innerRadius, r <= Self.outerRadius + 24, !segments.isEmpty else { return nil }
        // 0° 在正上方，順時針增加（AppKit 座標 y 向上）
        var angle = atan2(dx, dy) * 180 / .pi
        if angle < 0 { angle += 360 }
        let width = 360 / Double(segments.count)
        return min(Int((angle + width / 2).truncatingRemainder(dividingBy: 360) / width), segments.count - 1)
    }
}

/// 依檔案挑選輪盤上的格式與工具。
enum WheelCatalog {
    static let maxSegments = 10

    /// 常見格式排前面（依副檔名）。
    private static let preferred = ["pdf", "docx", "jpg", "png", "heic", "webp", "mp4", "gif", "mov", "m4a", "mp3", "wav", "flac",
                                    "xlsx", "csv", "pptx", "txt", "html", "md", "json", "yaml", "avif", "tiff", "ico", "icns",
                                    "aiff", "zip", "tar.gz"]

    static func applicable(_ info: QuickActionInfo, _ files: [URL]) -> Bool {
        let types = info.inputTypes.compactMap { UTType($0) }
        guard !types.isEmpty else { return false }
        if let tool = ToolRegistry.tool(id: info.toolID), files.count < tool.minimumFiles { return false }
        return files.allSatisfy { f in
            let t = ToolFiles.contentType(of: f)
            return types.contains { t.conforms(to: $0) }
        }
    }

    static func shortTitle(_ title: String) -> String {
        var t = title
        for prefix in ["轉成 ", "轉成", "轉換成 "] where t.hasPrefix(prefix) { t = String(t.dropFirst(prefix.count)) }
        if let paren = t.firstIndex(where: { $0 == "（" || $0 == "(" }) { t = String(t[..<paren]) }
        return t.trimmingCharacters(in: .whitespaces)
    }

    @MainActor
    static func segments(for files: [URL], mode: DragWheelController.Mode) -> [WheelSegment] {
        let sample = Array(files.prefix(20))
        let actions = QuickActionManifest.all.filter { applicable($0, sample) }
        var result: [WheelSegment] = []
        func tint(for info: QuickActionInfo) -> Color { ToolRegistry.tool(id: info.toolID)?.tint ?? .accentColor }

        switch mode {
        case .convert:
            let quick = actions.filter { $0.title.hasPrefix("轉成") }
            let primaryQuick = quick.filter { !$0.id.hasPrefix("other.") }
            let secondaryQuick = quick.filter { $0.id.hasPrefix("other.") }
            func addQuick(_ a: QuickActionInfo) {
                result.append(WheelSegment(id: a.id, title: shortTitle(a.title), subtitle: nil, symbol: a.symbol, tint: tint(for: a), action: .quick(a.id)))
            }
            func addFormat(_ f: ConversionFormat) {
                let name = f.displayName
                if result.contains(where: { $0.title.lowercased() == name.lowercased() || $0.id == "fmt.\(f.id)" }) { return }
                result.append(WheelSegment(id: "fmt.\(f.id)", title: name, subtitle: f.category.title, symbol: f.category.symbol,
                                           tint: ToolPalette.teal, action: .format(f)))
            }
            primaryQuick.forEach(addQuick)
            let targets = ConversionEngine.commonTargets(sample.prefix(5).map { ConversionEngine.targets(for: $0) })
                .sorted { rank($0) < rank($1) }
            // 壓縮檔、文字編碼類放在「更多格式」裡，除非來源本身就是壓縮檔
            let isArchive = sample.allSatisfy { ToolFiles.contentType(of: $0).conforms(to: .archive) }
            let main = targets.filter { isArchive || ($0.category != .archive && $0.category != .text) }
            let room = maxSegments - 1 - secondaryQuick.count
            for f in main where result.count < room { addFormat(f) }
            secondaryQuick.forEach(addQuick)
        case .actions:
            // 動作輪盤：檔案、資料夾、混合選取都能用，不需要「更多」
            return WheelFileAction.allCases.map {
                WheelSegment(id: "act.\($0.rawValue)", title: $0.title, subtitle: nil, symbol: $0.symbol, tint: ToolPalette.slate, action: .fileAction($0))
            }
        case .tools:
            for a in actions where !a.title.hasPrefix("轉成") && result.count < maxSegments - 1 {
                result.append(WheelSegment(id: a.id, title: shortTitle(a.title), subtitle: nil, symbol: a.symbol, tint: tint(for: a), action: .quick(a.id)))
            }
        }
        result.append(WheelSegment(id: "open", title: mode == .convert ? "更多格式" : "更多工具", subtitle: nil,
                                   symbol: "ellipsis.circle", tint: .gray, action: .openApp))
        return result
    }

    private static func rank(_ f: ConversionFormat) -> Int {
        let ext = f.fileExtension.lowercased()
        if let i = preferred.firstIndex(of: ext) { return i }
        return preferred.count + f.category.order * 10
    }
}

// MARK: - 外觀

private struct SectorShape: Shape {
    let start: Angle
    let end: Angle
    var inner: CGFloat
    var outer: CGFloat

    /// 內外半徑可動畫（滑過的那一格會往外長出來）。
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(inner, outer) }
        set { inner = newValue.first; outer = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        var p = Path()
        // SwiftUI 角度：0° 在右側、順時針；我們要 0° 在上方
        p.addArc(center: c, radius: outer, startAngle: start - .degrees(90), endAngle: end - .degrees(90), clockwise: false)
        p.addArc(center: c, radius: inner, startAngle: end - .degrees(90), endAngle: start - .degrees(90), clockwise: true)
        p.closeSubpath()
        return p
    }
}

struct WheelView: View {
    @ObservedObject var model: WheelModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 每一格的文字區塊都用同一個尺寸，圖示與標題才會對齊在同一圈上。
    /// 文字框是軸對齊的長方形，格子是扇形：九格、十格時斜角的格子四角會跨進隔壁格，
    /// 寬度依格數算過（半徑 138、高 52、留 2pt 邊距的最大寬：8 格 87、9 格 72、10 格 64）。
    private static func labelWidth(_ count: Int) -> CGFloat { count >= 10 ? 62 : count == 9 ? 70 : 78 }
    private static let labelHeight: CGFloat = 52

    /// 「文字辨識 (OCR)」這類帶括號的標題在括號前換行，不要被硬切在字中間。
    private static func wrapped(_ title: String) -> String {
        title.replacingOccurrences(of: " (", with: "\n(")
    }

    /// 進場：從起點格往兩側錯開展開，最遠的格子最多晚 0.08 秒；總長約 0.2 秒、幾乎不回彈。
    /// 減少動態效果時只淡入，不縮放、不位移、不錯開。
    private func entrance(_ i: Int, of n: Int) -> Animation {
        if reduceMotion { return .easeOut(duration: 0.12) }
        let d = abs(i - WheelModel.nearestIndex(angle: model.originAngle, count: n))
        let steps = Double(min(d, n - d)), farthest = Double(max(1, n / 2))
        return .spring(response: 0.22, dampingFraction: 0.86).delay(steps / farthest * 0.08)
    }

    private var frameAnimation: Animation { reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.22, dampingFraction: 0.86) }
    /// 減少動態效果時，縮放、旋轉、飛出都停在最終狀態
    private func grown(_ appeared: Bool) -> Bool { appeared || reduceMotion }

    private static let hoverAnimation = Animation.spring(response: 0.24, dampingFraction: 0.68)

    var body: some View {
        let n = max(model.segments.count, 1)
        let width = 360.0 / Double(n)
        let appeared = model.appeared
        ZStack {
            Circle()
                .fill(.regularMaterial)
                .frame(width: WheelModel.outerRadius * 2, height: WheelModel.outerRadius * 2)
                .shadow(color: .black.opacity(0.28), radius: 18, y: 6)
                .scaleEffect(grown(appeared) ? 1 : 0.8)
                .opacity(appeared ? 1 : 0)
                .animation(frameAnimation, value: appeared)

            ForEach(Array(model.segments.enumerated()), id: \.element.id) { i, seg in
                let start = Angle.degrees(Double(i) * width - width / 2)
                let end = Angle.degrees(Double(i) * width + width / 2)
                let hovered = model.hovered == i
                // 滑過的那一格往外長出來、往內縮一點，看起來像被拉起
                let inner = WheelModel.innerRadius - (hovered ? 4 : 0)
                let outer = WheelModel.outerRadius + (hovered ? 12 : 0)

                SectorShape(start: start, end: end, inner: inner, outer: outer)
                    .fill(seg.tint.opacity(hovered ? 1 : 0))
                    .shadow(color: seg.tint.opacity(hovered ? 0.45 : 0), radius: 10)
                    .scaleEffect(grown(appeared) ? 1 : 0.5)
                    .opacity(appeared ? 1 : 0)
                    .animation(entrance(i, of: n), value: appeared)
                    .animation(Self.hoverAnimation, value: hovered)

                SectorShape(start: start, end: end, inner: inner, outer: outer)
                    .stroke(Color.primary.opacity(hovered ? 0.16 : 0.08), lineWidth: hovered ? 1.5 : 1)
                    .scaleEffect(grown(appeared) ? 1 : 0.5)
                    .opacity(appeared ? 1 : 0)
                    .animation(entrance(i, of: n), value: appeared)
                    .animation(Self.hoverAnimation, value: hovered)

                let mid = (Double(i) * width - 90) * .pi / 180
                let r = (WheelModel.innerRadius + WheelModel.outerRadius) / 2 + 6 + (hovered ? 6 : 0)
                // 展開前文字收在中心附近，展開時往外飛到自己的位置
                let radius = grown(appeared) ? r : WheelModel.innerRadius * 0.4
                VStack(spacing: 4) {
                    Image(systemName: seg.symbol)
                        .font(.system(size: 17, weight: .semibold))
                        .frame(height: 20)
                        .scaleEffect(hovered ? 1.15 : 1)
                    Text(Self.wrapped(seg.title))
                        .font(.system(size: 12, weight: .bold))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.7)
                        .frame(width: Self.labelWidth(n), height: 28, alignment: .top)
                }
                .frame(width: Self.labelWidth(n), height: Self.labelHeight, alignment: .top)
                .foregroundStyle(hovered ? Color.white : (seg.tint == .gray ? Color.secondary : seg.tint))
                .opacity(appeared ? 1 : 0)
                .offset(x: cos(mid) * radius, y: sin(mid) * radius)
                .animation(entrance(i, of: n), value: appeared)
                .animation(Self.hoverAnimation, value: hovered)
            }

            // 中心：檔案與模式
            Circle()
                .fill(model.centerHovered ? Color.accentColor.opacity(0.25) : Color(nsColor: .windowBackgroundColor))
                .frame(width: WheelModel.innerRadius * 2 - 8, height: WheelModel.innerRadius * 2 - 8)
                .overlay(
                    Circle().strokeBorder(Color.accentColor.opacity(model.centerHovered ? 0.9 : 0), lineWidth: 2)
                )
                .overlay(
                    VStack(spacing: 2) {
                        if let f = model.files.first {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: f.path)).resizable().frame(width: 34, height: 34)
                        }
                        Text(model.files.count > 1 ? "\(model.files.count) 個檔案・\(model.mode.title)" : model.mode.title)
                            .font(.system(size: 12, weight: .bold))
                            .lineLimit(1).minimumScaleFactor(0.7)
                            .frame(width: WheelModel.innerRadius * 2 - 22)
                        // 圓形中心越靠下越窄：提示分兩行、寬度收小，才不會碰到圓邊
                        Text(DragWheelController.Mode.allCases.filter { $0 != model.mode }.map { "\($0.key.symbol) \($0.title)" }.joined(separator: "  ") + "\nesc 取消")
                            .font(.system(size: 9)).foregroundStyle(.secondary)
                            .lineLimit(2).multilineTextAlignment(.center).minimumScaleFactor(0.8)
                            .frame(width: WheelModel.innerRadius * 2 - 40)
                    }
                )
                .shadow(color: .black.opacity(0.12), radius: 4)
                .scaleEffect(model.centerHovered ? 1.06 : 1)
                .animation(Self.hoverAnimation, value: model.centerHovered)
                .scaleEffect(grown(appeared) ? 1 : 0.65)
                .opacity(appeared ? 1 : 0)
                .animation(frameAnimation, value: appeared)
        }
        .frame(width: WheelModel.diameter + 40, height: WheelModel.diameter + 40)
        .rotationEffect(.degrees(grown(appeared) ? 0 : -6))
        .animation(frameAnimation, value: appeared)
    }
}

/// 接收拖放的透明層：依游標位置計算目前在哪一格，放開時執行。
final class WheelDropView: NSView {
    private let model: WheelModel

    init(frame: NSRect, model: WheelModel) {
        self.model = model
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    private func locate(_ sender: NSDraggingInfo) -> (Int?, Bool) {
        let p = convert(sender.draggingLocation, from: nil)
        let dx = p.x - bounds.midX, dy = p.y - bounds.midY
        let center = sqrt(dx * dx + dy * dy) < WheelModel.innerRadius
        return (MainActor.assumeIsolated { model.segmentIndex(dx: dx, dy: dy) }, center)
    }

    private func update(_ sender: NSDraggingInfo) -> NSDragOperation {
        let (index, center) = locate(sender)
        MainActor.assumeIsolated {
            if model.hovered != index { model.hovered = index; NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
            model.centerHovered = center
        }
        return (index != nil || center) ? .copy : []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { update(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { update(sender) }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        MainActor.assumeIsolated { model.hovered = nil; model.centerHovered = false }
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let (index, center) = locate(sender)
        guard !urls.isEmpty else { return false }
        return MainActor.assumeIsolated {
            if let index, index < model.segments.count {
                DragWheelController.shared.perform(model.segments[index], files: urls)
                return true
            }
            if center {
                DragWheelController.shared.perform(WheelSegment(id: "open", title: "", subtitle: nil, symbol: "", tint: .gray, action: .openApp), files: urls)
                return true
            }
            return false
        }
    }
}

/// 設定三種輪盤各用哪個按鍵（設定視窗與整合頁共用）。
struct WheelKeySettings: View {
    @AppStorage(DragWheelController.Mode.convert.keySetting) private var convertKey = WheelKey.shift.rawValue
    @AppStorage(DragWheelController.Mode.tools.keySetting) private var toolsKey = WheelKey.command.rawValue
    @AppStorage(DragWheelController.Mode.actions.keySetting) private var actionsKey = WheelKey.control.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("轉換輪盤", "arrow.triangle.2.circlepath", $convertKey)
            row("工具輪盤", "wrench.and.screwdriver", $toolsKey)
            row("動作輪盤", "bolt", $actionsKey)
            if Set([convertKey, toolsKey, actionsKey]).count < 3 {
                Label("有兩個輪盤用了同一個按鍵，只會開啟排在前面的那個", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func row(_ title: String, _ symbol: String, _ value: Binding<String>) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            Picker("", selection: value) {
                ForEach(WheelKey.allCases) { Text($0.title).tag($0.rawValue) }
            }
            .labelsHidden()
            .frame(width: 160)
        }
    }
}
