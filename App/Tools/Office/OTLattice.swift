import CoreGraphics
import Foundation

// 依表格框線（lattice）重建表格：把一頁上互相相交的水平線與垂直線連成一張格子，
// 缺少隔線的相鄰格子視為合併儲存格。座標都是顯示座標（左上原點，單位為點）。
// 做法參考 Camelot／Tabula 的 lattice 模式（MIT）：以框線決定儲存格，文字只負責填進去。

struct OTLatticeCell: Sendable {
    var row: Int
    var col: Int
    var rowSpan: Int
    var colSpan: Int
    var frame: CGRect
}

struct OTLatticeTable: Sendable {
    var frame: CGRect
    var xs: [CGFloat]
    var ys: [CGFloat]
    var cells: [OTLatticeCell]
    var rows: Int { ys.count - 1 }
    var cols: Int { xs.count - 1 }
}

enum OTLattice {
    private struct Seg { var pos: CGFloat; var from: CGFloat; var to: CGFloat }

    /// 線的位置差在這個範圍內視為同一條線（兩個格子各畫一次共用的邊，位置常差一點點）。
    private static let posTolerance: CGFloat = 1.5
    /// 線與線相交、前後相接的容許距離。
    private static let touchTolerance: CGFloat = 2.5
    private static let minLength: CGFloat = 6

    static func tables(_ rulings: OTRulings) -> [OTLatticeTable] {
        // 合併是 O(n²)：線太多通常是向量圖或雜訊，先擋掉
        guard rulings.vertical.count <= 5000, rulings.horizontal.count <= 5000 else { return [] }
        let v = merge(rulings.vertical.filter { $0.to - $0.from >= minLength }.map { Seg(pos: $0.pos, from: $0.from, to: $0.to) })
        let h = merge(rulings.horizontal.filter { $0.to - $0.from >= minLength }.map { Seg(pos: $0.pos, from: $0.from, to: $0.to) })
        // 太多線通常是向量圖或掃描雜訊，不是表格
        guard v.count >= 2, h.count >= 2, v.count <= 800, h.count <= 800 else { return [] }

        // 垂直線與水平線相交就算同一張表：並查集
        var parent = Array(0..<(v.count + h.count))
        func find(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        for (i, a) in v.enumerated() {
            for (j, b) in h.enumerated() {
                let tol = touchTolerance
                if a.pos >= b.from - tol, a.pos <= b.to + tol, b.pos >= a.from - tol, b.pos <= a.to + tol {
                    let ra = find(i), rb = find(v.count + j)
                    if ra != rb { parent[ra] = rb }
                }
            }
        }
        var groups: [Int: (v: [Seg], h: [Seg])] = [:]
        for (i, s) in v.enumerated() { groups[find(i), default: ([], [])].v.append(s) }
        for (j, s) in h.enumerated() { groups[find(v.count + j), default: ([], [])].h.append(s) }

        var result: [OTLatticeTable] = []
        for (_, g) in groups where g.v.count >= 2 && g.h.count >= 2 {
            if let t = build(vertical: g.v, horizontal: g.h) { result.append(t) }
        }
        return result.sorted { $0.frame.minY < $1.frame.minY }
    }

    /// 位置相同（±容許）而且前後相接的線段合成一條。
    private static func merge(_ segs: [Seg]) -> [Seg] {
        let sorted = segs.sorted { $0.pos != $1.pos ? $0.pos < $1.pos : $0.from < $1.from }
        var out: [Seg] = []
        for s in sorted {
            if let i = out.lastIndex(where: { abs($0.pos - s.pos) <= posTolerance && s.from <= $0.to + touchTolerance && s.to >= $0.from - touchTolerance }) {
                out[i].from = min(out[i].from, s.from)
                out[i].to = max(out[i].to, s.to)
            } else {
                out.append(s)
            }
        }
        return out
    }

    /// 把位置相近的值合成一個（取平均），由小到大。
    private static func cluster(_ values: [CGFloat]) -> [CGFloat] {
        var out: [[CGFloat]] = []
        for x in values.sorted() {
            if let last = out.last, let ref = last.first, x - ref <= posTolerance { out[out.count - 1].append(x) } else { out.append([x]) }
        }
        return out.map { $0.reduce(0, +) / CGFloat($0.count) }
    }

    /// 在 pos 這條線上，覆蓋 lo…hi 範圍的長度。
    private static func covered(_ segs: [Seg], pos: CGFloat, lo: CGFloat, hi: CGFloat) -> CGFloat {
        var intervals: [(CGFloat, CGFloat)] = []
        for s in segs where abs(s.pos - pos) <= posTolerance {
            let a = max(s.from, lo), b = min(s.to, hi)
            if b > a { intervals.append((a, b)) }
        }
        intervals.sort { $0.0 < $1.0 }
        var total: CGFloat = 0
        var end = -CGFloat.greatestFiniteMagnitude
        for (a, b) in intervals {
            let start = max(a, end)
            if b > start { total += b - start; end = b }
        }
        return total
    }

    /// 雙線框（例如表頭下的兩條線，相距 3pt 以內）合併成一條，否則會多出一列 2–3pt 高的假格子，整張表被當成雜訊退回對齊模式。
    /// 只合併成對的線：三條以上擠在一起（斜線網底、陰影線）仍是雜訊，回傳 nil。
    /// 合併後兩條原線離中線都在 posTolerance 內，covered() 判斷牆的時候兩條都看得到。
    private static func mergeDoubleRules(_ values: [CGFloat]) -> [CGFloat]? {
        var out: [CGFloat] = []
        var paired = false
        for v in values {
            if let last = out.last, v - last <= posTolerance * 2 {
                guard !paired else { return nil }
                out[out.count - 1] = (last + v) / 2
                paired = true
            } else {
                out.append(v)
                paired = false
            }
        }
        return out
    }

    private static func build(vertical: [Seg], horizontal: [Seg]) -> OTLatticeTable? {
        guard let xs = mergeDoubleRules(cluster(vertical.map(\.pos))), let ys = mergeDoubleRules(cluster(horizontal.map(\.pos))) else { return nil }
        guard xs.count >= 3, ys.count >= 3 else { return nil }
        let cols = xs.count - 1, rows = ys.count - 1
        guard rows * cols <= 4000 else { return nil }
        // 太小的格子（小於一個字）不是儲存格，通常是雜訊
        guard (1..<xs.count).allSatisfy({ xs[$0] - xs[$0 - 1] >= 4 }), (1..<ys.count).allSatisfy({ ys[$0] - ys[$0 - 1] >= 4 }) else { return nil }

        // 格與格之間有沒有牆：邊長的 70% 以上被線蓋住就算有
        func vWall(_ r: Int, _ c: Int) -> Bool {   // 第 c 欄左邊的牆（c = 0 或 cols 是外框，一律當作有牆）
            if c == 0 || c == cols { return true }
            let lo = ys[r], hi = ys[r + 1]
            return covered(vertical, pos: xs[c], lo: lo, hi: hi) >= (hi - lo) * 0.7
        }
        func hWall(_ r: Int, _ c: Int) -> Bool {   // 第 r 列上面的牆
            if r == 0 || r == rows { return true }
            let lo = xs[c], hi = xs[c + 1]
            return covered(horizontal, pos: ys[r], lo: lo, hi: hi) >= (hi - lo) * 0.7
        }

        var owner = Array(0..<(rows * cols))
        func find(_ i: Int) -> Int {
            var i = i
            while owner[i] != i { owner[i] = owner[owner[i]]; i = owner[i] }
            return i
        }
        func union(_ a: Int, _ b: Int) { let ra = find(a), rb = find(b); if ra != rb { owner[ra] = rb } }
        for r in 0..<rows {
            for c in 0..<cols {
                if c + 1 < cols, !vWall(r, c + 1) { union(r * cols + c, r * cols + c + 1) }
                if r + 1 < rows, !hWall(r + 1, c) { union(r * cols + c, (r + 1) * cols + c) }
            }
        }
        // 每個合併區必須是長方形；不是的話整張表都不合併（寧可每格獨立，也不要猜錯）
        var regions: [Int: (r0: Int, r1: Int, c0: Int, c1: Int, count: Int)] = [:]
        for r in 0..<rows {
            for c in 0..<cols {
                let k = find(r * cols + c)
                var e = regions[k] ?? (r, r, c, c, 0)
                e.r0 = min(e.r0, r); e.r1 = max(e.r1, r); e.c0 = min(e.c0, c); e.c1 = max(e.c1, c); e.count += 1
                regions[k] = e
            }
        }
        let rectangular = regions.values.allSatisfy { ($0.r1 - $0.r0 + 1) * ($0.c1 - $0.c0 + 1) == $0.count }
        var cells: [OTLatticeCell] = []
        if rectangular {
            for e in regions.values {
                cells.append(OTLatticeCell(row: e.r0, col: e.c0, rowSpan: e.r1 - e.r0 + 1, colSpan: e.c1 - e.c0 + 1,
                                           frame: CGRect(x: xs[e.c0], y: ys[e.r0], width: xs[e.c1 + 1] - xs[e.c0], height: ys[e.r1 + 1] - ys[e.r0])))
            }
        } else {
            for r in 0..<rows { for c in 0..<cols {
                cells.append(OTLatticeCell(row: r, col: c, rowSpan: 1, colSpan: 1,
                                           frame: CGRect(x: xs[c], y: ys[r], width: xs[c + 1] - xs[c], height: ys[r + 1] - ys[r])))
            } }
        }
        cells.sort { $0.row != $1.row ? $0.row < $1.row : $0.col < $1.col }
        return OTLatticeTable(frame: CGRect(x: xs[0], y: ys[0], width: xs[cols] - xs[0], height: ys[rows] - ys[0]), xs: xs, ys: ys, cells: cells)
    }
}
