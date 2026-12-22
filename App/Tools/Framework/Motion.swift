import AppKit
import SwiftUI

/// 全 App 共用的動畫節奏。輪盤有自己的一套（DragWheel）。
enum Motion {
    /// 滑過、按下、拖放提示
    static let quick = Animation.easeOut(duration: 0.13)
    /// 換頁、卡片增減、狀態切換
    static let page = Animation.snappy(duration: 0.24)
    /// 換頁：新畫面淡入並微微上移，舊畫面立刻移除。舊畫面留著淡出的話，還會收到點擊，也會跟著已清空的資料閃出錯誤內容
    static let swap = AnyTransition.asymmetric(insertion: .opacity.combined(with: .offset(y: 8)), removal: .identity)
    /// 完成時的打勾
    static let celebrate = Animation.spring(response: 0.42, dampingFraction: 0.62)
}

extension Motion {
    /// 旋轉動畫用的累加角度：270° → 0° 是再轉 90°，不是倒轉 270°。
    static func shortestTurn(from old: Int, to new: Int) -> Int {
        let d = ((new - old) % 360 + 360) % 360
        return d > 180 ? d - 360 : d
    }
}

/// 系統開啟「減少動態效果」時，底下所有 SwiftUI 動畫一律關掉。
struct ReducedMotion: ViewModifier {
    let reduce: Bool

    func body(content: Content) -> some View {
        content.transaction { t in
            if reduce {
                t.animation = nil
                t.disablesAnimations = true
            }
        }
    }
}

private struct SystemReducedMotion: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    func body(content: Content) -> some View { content.modifier(ReducedMotion(reduce: reduce)) }
}

extension View {
    /// 每個視窗的最外層套一次。
    func respectsReducedMotion() -> some View { modifier(SystemReducedMotion()) }
}

/// 浮動面板的淡入淡出。淡出途中又要顯示時，舊的淡出不會把面板關掉。
@MainActor
final class PanelFade {
    private var token = 0
    private var pending: (() -> Void)?

    private var duration: Double { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.16 }

    func show(_ panel: NSPanel) {
        token &+= 1
        flush()
        if !panel.isVisible { panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            panel.animator().alphaValue = 1
        }
    }

    /// `cleanup` 一定會執行一次：淡出結束時，或中途又顯示時。
    func hide(_ panel: NSPanel, cleanup: @escaping () -> Void = {}) {
        flush()
        guard panel.isVisible else { cleanup(); return }
        token &+= 1
        let mine = token
        pending = cleanup
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            panel.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                guard self.token == mine else { return }
                panel.orderOut(nil)
                self.flush()
            }
        })
    }

    /// 立刻執行還沒跑的清理。
    func flush() {
        let work = pending
        pending = nil
        work?()
    }
}
