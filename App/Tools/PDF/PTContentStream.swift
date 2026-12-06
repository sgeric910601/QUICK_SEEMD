import Foundation

// PDF 頁面內容串流的解析：切成「運算元＋運算子」，並記下每個指令在原始資料中的位置，
// 改寫時只替換需要改的指令，其他位元組原封不動。輸入來自外部檔案，所有讀取都做邊界檢查。

indirect enum PTOperand {
    case number(Double)
    case name(String)
    case string(Data)
    case array([PTOperand])
    case dictionary([String: PTOperand])
    case keyword(String)

    var number: Double? { if case .number(let v) = self { return v } else { return nil } }
    var name: String? { if case .name(let v) = self { return v } else { return nil } }
    var string: Data? { if case .string(let v) = self { return v } else { return nil } }
    var array: [PTOperand]? { if case .array(let v) = self { return v } else { return nil } }
    var dictionary: [String: PTOperand]? { if case .dictionary(let v) = self { return v } else { return nil } }
}

struct PTContentOperation {
    let op: String
    let operands: [PTOperand]
    /// 這個指令（含運算元）在原始資料中的範圍
    let range: Range<Int>
}

enum PTContentError: Error {
    case malformed(String)
}

struct PTContentParser {
    private let bytes: [UInt8]
    private var p = 0
    private static let maxDepth = 32
    private static let maxOperands = 65_536

    static func parse(_ data: Data) throws -> [PTContentOperation] {
        var parser = PTContentParser(bytes: [UInt8](data))
        return try parser.run()
    }

    private init(bytes: [UInt8]) { self.bytes = bytes }

    private static func isWhitespace(_ b: UInt8) -> Bool { b == 0 || b == 9 || b == 10 || b == 12 || b == 13 || b == 32 }
    private static func isDelimiter(_ b: UInt8) -> Bool { "()<>[]{}/%".utf8.contains(b) }

    private mutating func run() throws -> [PTContentOperation] {
        var ops: [PTContentOperation] = []
        var operands: [PTOperand] = []
        var start: Int?
        while true {
            skipWhitespaceAndComments()
            guard p < bytes.count else { break }
            let tokenStart = p
            if start == nil { start = tokenStart }
            if let operand = try readOperand(depth: 0) {
                operands.append(operand)
                if operands.count > Self.maxOperands { throw PTContentError.malformed("too many operands") }
                continue
            }
            // 運算子（關鍵字）
            let word = readKeyword()
            guard !word.isEmpty else { throw PTContentError.malformed("unexpected byte \(bytes[p]) at \(p)") }
            if word == "true" || word == "false" || word == "null" {
                operands.append(.keyword(word))
                continue
            }
            if word == "BI" {
                try skipInlineImage()
                ops.append(PTContentOperation(op: "BI", operands: [], range: (start ?? tokenStart)..<p))
            } else {
                ops.append(PTContentOperation(op: word, operands: operands, range: (start ?? tokenStart)..<p))
            }
            operands.removeAll(keepingCapacity: true)
            start = nil
        }
        return ops
    }

    private mutating func skipWhitespaceAndComments() {
        while p < bytes.count {
            if Self.isWhitespace(bytes[p]) { p += 1; continue }
            if bytes[p] == UInt8(ascii: "%") {
                while p < bytes.count, bytes[p] != 10, bytes[p] != 13 { p += 1 }
                continue
            }
            break
        }
    }

    /// 讀一個運算元；目前位置不是運算元時回傳 nil（不移動位置）。
    private mutating func readOperand(depth: Int) throws -> PTOperand? {
        guard depth < Self.maxDepth else { throw PTContentError.malformed("nesting too deep") }
        guard p < bytes.count else { return nil }
        let b = bytes[p]
        switch b {
        case UInt8(ascii: "/"):
            p += 1
            return .name(readNameBody())
        case UInt8(ascii: "("):
            return .string(try readLiteralString())
        case UInt8(ascii: "<"):
            if p + 1 < bytes.count, bytes[p + 1] == UInt8(ascii: "<") {
                p += 2
                return .dictionary(try readDictionaryBody(depth: depth + 1))
            }
            return .string(try readHexString())
        case UInt8(ascii: "["):
            p += 1
            var items: [PTOperand] = []
            while true {
                skipWhitespaceAndComments()
                guard p < bytes.count else { throw PTContentError.malformed("unterminated array") }
                if bytes[p] == UInt8(ascii: "]") { p += 1; break }
                if let item = try readOperand(depth: depth + 1) {
                    items.append(item)
                } else {
                    let word = readKeyword()
                    guard !word.isEmpty else { throw PTContentError.malformed("bad array item") }
                    items.append(.keyword(word))
                }
                if items.count > Self.maxOperands { throw PTContentError.malformed("array too long") }
            }
            return .array(items)
        case UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "0")...UInt8(ascii: "9"):
            return readNumber()
        default:
            return nil
        }
    }

    private mutating func readNameBody() -> String {
        var out: [UInt8] = []
        while p < bytes.count, !Self.isWhitespace(bytes[p]), !Self.isDelimiter(bytes[p]) {
            if bytes[p] == UInt8(ascii: "#"), p + 2 < bytes.count, let v = UInt8(String(decoding: bytes[(p + 1)...(p + 2)], as: UTF8.self), radix: 16) {
                out.append(v)
                p += 3
            } else {
                out.append(bytes[p])
                p += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private mutating func readKeyword() -> String {
        let s = p
        while p < bytes.count, !Self.isWhitespace(bytes[p]), !Self.isDelimiter(bytes[p]) { p += 1 }
        return String(decoding: bytes[s..<p], as: UTF8.self)
    }

    private mutating func readNumber() -> PTOperand? {
        let s = p
        if p < bytes.count, bytes[p] == UInt8(ascii: "+") || bytes[p] == UInt8(ascii: "-") { p += 1 }
        while p < bytes.count, (bytes[p] >= UInt8(ascii: "0") && bytes[p] <= UInt8(ascii: "9")) || bytes[p] == UInt8(ascii: ".") { p += 1 }
        // 有些產生器會寫出「--5」之類的怪數字：照一般閱讀器的做法，讀不懂就當 0
        var text = String(decoding: bytes[s..<p], as: UTF8.self)
        while text.hasPrefix("--") || text.hasPrefix("+-") || text.hasPrefix("-+") { text.removeFirst() }
        let v = Double(text) ?? 0
        return .number(v.isFinite ? v : 0)
    }

    private mutating func readLiteralString() throws -> Data {
        p += 1  // (
        var out = Data()
        var depth = 1
        while p < bytes.count {
            let b = bytes[p]
            p += 1
            switch b {
            case UInt8(ascii: "\\"):
                guard p < bytes.count else { throw PTContentError.malformed("bad escape") }
                let e = bytes[p]
                p += 1
                switch e {
                case UInt8(ascii: "n"): out.append(10)
                case UInt8(ascii: "r"): out.append(13)
                case UInt8(ascii: "t"): out.append(9)
                case UInt8(ascii: "b"): out.append(8)
                case UInt8(ascii: "f"): out.append(12)
                case 13:
                    if p < bytes.count, bytes[p] == 10 { p += 1 }
                case 10:
                    break
                case UInt8(ascii: "0")...UInt8(ascii: "7"):
                    var v = Int(e - UInt8(ascii: "0"))
                    var n = 1
                    while n < 3, p < bytes.count, bytes[p] >= UInt8(ascii: "0"), bytes[p] <= UInt8(ascii: "7") {
                        v = v * 8 + Int(bytes[p] - UInt8(ascii: "0"))
                        p += 1
                        n += 1
                    }
                    out.append(UInt8(v & 0xFF))
                default:
                    out.append(e)
                }
            case UInt8(ascii: "("):
                depth += 1
                out.append(b)
            case UInt8(ascii: ")"):
                depth -= 1
                if depth == 0 { return out }
                out.append(b)
            default:
                out.append(b)
            }
        }
        throw PTContentError.malformed("unterminated string")
    }

    private mutating func readHexString() throws -> Data {
        p += 1  // <
        var out = Data()
        var high: UInt8?
        while p < bytes.count {
            let b = bytes[p]
            p += 1
            if b == UInt8(ascii: ">") {
                if let h = high { out.append(h << 4) }
                return out
            }
            if Self.isWhitespace(b) { continue }
            guard let v = Self.hexValue(b) else { throw PTContentError.malformed("bad hex string") }
            if let h = high {
                out.append(h << 4 | v)
                high = nil
            } else {
                high = v
            }
        }
        throw PTContentError.malformed("unterminated hex string")
    }

    private static func hexValue(_ b: UInt8) -> UInt8? {
        switch b {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return b - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return b - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return b - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    private mutating func readDictionaryBody(depth: Int) throws -> [String: PTOperand] {
        var dict: [String: PTOperand] = [:]
        while true {
            skipWhitespaceAndComments()
            guard p < bytes.count else { throw PTContentError.malformed("unterminated dictionary") }
            if bytes[p] == UInt8(ascii: ">") {
                guard p + 1 < bytes.count, bytes[p + 1] == UInt8(ascii: ">") else { throw PTContentError.malformed("bad dictionary end") }
                p += 2
                return dict
            }
            guard bytes[p] == UInt8(ascii: "/") else { throw PTContentError.malformed("dictionary key") }
            p += 1
            let key = readNameBody()
            skipWhitespaceAndComments()
            if let value = try readOperand(depth: depth + 1) {
                dict[key] = value
            } else {
                let word = readKeyword()
                guard !word.isEmpty else { throw PTContentError.malformed("dictionary value") }
                dict[key] = .keyword(word)
            }
        }
    }

    /// BI … ID <二進位資料> EI：整段跳過（圖片資料可能含任何位元組）。
    private mutating func skipInlineImage() throws {
        // 找 ID 關鍵字
        while true {
            skipWhitespaceAndComments()
            guard p < bytes.count else { throw PTContentError.malformed("unterminated inline image") }
            if try readOperand(depth: 1) != nil { continue }
            let word = readKeyword()
            if word == "ID" { break }
            guard !word.isEmpty else { throw PTContentError.malformed("inline image dictionary") }
        }
        p += 1  // ID 後面的一個空白
        // 資料結束於「空白 EI 空白／結尾」
        while p + 1 < bytes.count {
            if bytes[p] == UInt8(ascii: "E"), bytes[p + 1] == UInt8(ascii: "I"),
               p > 0, Self.isWhitespace(bytes[p - 1]),
               p + 2 >= bytes.count || Self.isWhitespace(bytes[p + 2]) || Self.isDelimiter(bytes[p + 2]) {
                p += 2
                return
            }
            p += 1
        }
        throw PTContentError.malformed("inline image without EI")
    }
}

// MARK: - 序列化（改寫指令用）

enum PTContentWriter {
    static func hex(_ data: Data) -> String {
        "<" + data.map { String(format: "%02X", $0) }.joined() + ">"
    }

    static func number(_ v: Double) -> String {
        guard v.isFinite else { return "0" }
        if v == v.rounded(), abs(v) < 1e9 { return String(Int(v)) }
        var s = String(format: "%.4f", v)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s == "-0" ? "0" : s
    }

    static func name(_ n: String) -> String {
        var out = "/"
        for b in n.utf8 {
            if b < 33 || b > 126 || "()<>[]{}/%#".utf8.contains(b) {
                out += String(format: "#%02X", b)
            } else {
                out.append(Character(UnicodeScalar(b)))
            }
        }
        return out
    }
}

extension PTContentWriter {
    static func operand(_ o: PTOperand) -> String {
        switch o {
        case .number(let v): return number(v)
        case .name(let n): return name(n)
        case .string(let d): return hex(d)
        case .array(let items): return "[" + items.map(operand).joined(separator: " ") + "]"
        case .dictionary(let d): return "<<" + d.sorted { $0.key < $1.key }.map { " \(name($0.key)) \(operand($0.value))" }.joined() + " >>"
        case .keyword(let k): return k
        }
    }
}

enum PTContentRewriter {
    /// 把運算元中屬於 names 的資源名稱加上前綴（併入另一頁時避免名稱衝突）；其他內容照抄。
    static func renaming(_ data: Data, names: Set<String>, prefix: String) throws -> Data {
        let ops = try PTContentParser.parse(data)
        let source = [UInt8](data)
        var out = Data()
        for op in ops {
            func touches(_ o: PTOperand) -> Bool {
                switch o {
                case .name(let n): return names.contains(n)
                case .array(let items): return items.contains(where: touches)
                case .dictionary(let d): return d.values.contains(where: touches)
                default: return false
                }
            }
            func renamed(_ o: PTOperand) -> PTOperand {
                switch o {
                case .name(let n) where names.contains(n): return .name(prefix + n)
                case .array(let items): return .array(items.map(renamed))
                case .dictionary(let d): return .dictionary(d.mapValues(renamed))
                default: return o
                }
            }
            if op.op == "BI" || !op.operands.contains(where: touches) {
                out.append(contentsOf: source[op.range])
            } else {
                let operands = op.operands.map { PTContentWriter.operand(renamed($0)) }
                out.append(Data((operands + [op.op]).joined(separator: " ").utf8))
            }
            out.append(0x0A)
        }
        return out
    }
}
