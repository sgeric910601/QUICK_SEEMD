import Foundation
// CVProcess（Converter 的外部指令執行器）檢查：逐行輸出、寫檔、錯誤訊息，以及不會卡住的情況——
// 子程序忽略 SIGTERM、孫程序佔住輸出管線、逾時。全部只用系統內建的 sh / sleep / printf，不需要任何檔案。
setvbuf(stdout, nil, _IOLBF, 0)
// 看門狗：任何一項卡住就判失敗，不讓檢查本身無限等下去
DispatchQueue.global().asyncAfter(deadline: .now() + 90) { print("  ✗ 超過 90 秒仍未結束：有一項卡住了"); exit(1) }
var failures = 0
func check(_ ok: Bool, _ m: String) { print(ok ? "  ✓ \(m)" : "  ✗ \(m)"); if !ok { failures += 1 } }
func elapsed(since t: Date) -> String { String(format: "%.1f 秒", Date().timeIntervalSince(t)) }

/// 目前開著的檔案描述子數（用來確認管線沒有被卡住的讀取執行緒留著）。
func openFDs() -> Int { (0..<4096).filter { fcntl(Int32($0), F_GETFD) != -1 }.count }

func expectError(_ body: () async throws -> Void) async -> Error? {
    do { try await body(); return nil } catch { return error }
}

let sh = "/bin/sh"
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("process-check-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }

print("一般執行")
do {
    let out = try await CVProcess.run(sh, ["-c", "printf out; printf err >&2; exit 3"])
    check(out.stdoutText == "out" && out.stderrText == "err" && out.status == 3, "stdout、stderr、結束碼各自分開（\(out.status)）")

    let lines = LineBox()
    _ = try await CVProcess.run(sh, ["-c", "printf 'a\\nbb\\n'; sleep 0.2; printf 'ccc'"]) { lines.add($0) }
    check(lines.all == ["a", "bb", "ccc"], "逐行回呼完整送出，最後一行沒有換行也會送（\(lines.all)）")

    let big = try await CVProcess.run(sh, ["-c", "head -c 3000000 /dev/zero"])
    check(big.stdout.count == 3_000_000, "大量輸出完整收到（\(big.stdout.count) 位元組）")

    let file = tmp.appendingPathComponent("out.txt")
    _ = try await CVProcess.run(sh, ["-c", "printf hello"], stdoutFile: file)
    check((try? String(contentsOf: file, encoding: .utf8)) == "hello", "stdout 寫入指定檔案")

    let err = await expectError { try await CVProcess.runChecked(sh, ["-c", "echo 壞掉了 >&2; exit 1"], toolName: "測試") }
    if case ConversionError.toolFailed(let tool, let message)? = err {
        check(tool == "測試" && message.contains("壞掉了"), "失敗時錯誤帶 stderr 內容")
    } else { check(false, "失敗時應丟出 toolFailed（\(String(describing: err))）") }

    let missing = await expectError { _ = try await CVProcess.run("/nonexistent/tool", []) }
    if case ConversionError.toolFailed? = missing { check(true, "執行檔不存在時丟出錯誤，不會當掉") } else { check(false, "執行檔不存在（\(String(describing: missing))）") }

    // 同時跑很多個，輸出不會串在一起
    let results = try await withThrowingTaskGroup(of: (Int, String).self) { g in
        for i in 0..<24 { g.addTask { (i, try await CVProcess.run(sh, ["-c", "printf \(i)"]).stdoutText) } }
        return try await g.reduce(into: [:]) { $0[$1.0] = $1.1 }
    }
    check(results.count == 24 && results.allSatisfy { $0.value == "\($0.key)" }, "同時執行 24 個，各自拿到自己的輸出")
}

print("不會卡住")
do {
    // 孫程序在背景佔住 stdout：子程序已結束，不能等孫程序（8 秒）結束才返回，也不能把管線一直留著
    try? await Task.sleep(nanoseconds: 300_000_000)
    let baseline = openFDs()
    var t = Date()
    let out = try await CVProcess.run(sh, ["-c", "sleep 8 & echo done"])
    let took = Date().timeIntervalSince(t)
    check(out.stdoutText.contains("done") && took < 8, "孫程序佔住管線時仍準時返回（\(elapsed(since: t))）")
    try? await Task.sleep(nanoseconds: 300_000_000)
    check(openFDs() <= baseline, "返回後管線已關閉，沒有讀取執行緒卡著（描述子 \(baseline) → \(openFDs())）")

    // 取消：忽略 SIGTERM 的子程序要被強制結束
    t = Date()
    let task = Task { try await CVProcess.run(sh, ["-c", "trap '' TERM; while :; do sleep 0.1; done"]) }
    try? await Task.sleep(nanoseconds: 300_000_000)
    task.cancel()
    let cancelled = await expectError { _ = try await task.value }
    let cancelTook = Date().timeIntervalSince(t)
    if case ConversionError.cancelled? = cancelled { check(cancelTook < 6, "取消忽略 SIGTERM 的子程序：改送 SIGKILL（\(elapsed(since: t))）") }
    else { check(false, "取消應丟出 cancelled（\(String(describing: cancelled))，\(elapsed(since: t))）") }

    // 取消時，子程序叫起來的孫程序也要一起結束（否則像 pandoc 叫的 LaTeX 會在背景繼續寫檔）
    func alive(_ marker: String) -> Bool {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep"); p.arguments = ["-f", marker]
        p.standardOutput = FileHandle.nullDevice; try? p.run(); p.waitUntilExit(); return p.terminationStatus == 0
    }
    let marker = "sleep 37.\(getpid())"
    let tree = Task { try await CVProcess.run(sh, ["-c", "\(marker) & \(marker) & wait"]) }
    try? await Task.sleep(nanoseconds: 400_000_000)
    let started = alive(marker)
    tree.cancel()
    _ = await expectError { _ = try await tree.value }
    try? await Task.sleep(nanoseconds: 300_000_000)
    check(started && !alive(marker), "取消時孫程序一起終止（啟動 \(started)、取消後仍在 \(alive(marker))）")
    if alive(marker) { _ = try? await CVProcess.run("/usr/bin/pkill", ["-f", marker]) }

    t = Date()
    let deep = await expectError { _ = try await CVProcess.run(sh, ["-c", "sh -c 'trap \"\" TERM; \(marker); :' & wait"], timeout: 1) }
    // 呼叫會先返回，SIGKILL 在送出 SIGTERM 2 秒後才到：最多等 3 秒
    for _ in 0..<30 where alive(marker) { try? await Task.sleep(nanoseconds: 100_000_000) }
    var deepTimedOut = false
    if case ConversionError.toolFailed(_, let m)? = deep { deepTimedOut = m.contains("逾時") }
    check(deepTimedOut && !alive(marker) && Date().timeIntervalSince(t) < 6, "逾時時忽略 SIGTERM 的孫程序也會被 SIGKILL（\(elapsed(since: t))）")
    if alive(marker) { _ = try? await CVProcess.run("/usr/bin/pkill", ["-f", marker]) }

    // 取消一般子程序：很快結束
    t = Date()
    let quick = Task { try await CVProcess.run("/bin/sleep", ["30"]) }
    try? await Task.sleep(nanoseconds: 200_000_000)
    quick.cancel()
    let qErr = await expectError { _ = try await quick.value }
    if case ConversionError.cancelled? = qErr { check(Date().timeIntervalSince(t) < 2, "取消一般子程序（\(elapsed(since: t))）") }
    else { check(false, "取消一般子程序（\(String(describing: qErr))）") }

    t = Date()
    let timedOut = await expectError { _ = try await CVProcess.run("/bin/sleep", ["30"], timeout: 1) }
    if case ConversionError.toolFailed(_, let message)? = timedOut {
        check(message.contains("逾時") && Date().timeIntervalSince(t) < 4, "逾時會終止子程序並說明原因（\(elapsed(since: t))）")
    } else { check(false, "逾時應丟出 toolFailed（\(String(describing: timedOut))）") }

    t = Date()
    let stubborn = await expectError { _ = try await CVProcess.run(sh, ["-c", "trap '' TERM; while :; do sleep 0.1; done"], timeout: 1) }
    if case ConversionError.toolFailed? = stubborn { check(Date().timeIntervalSince(t) < 6, "逾時遇到忽略 SIGTERM 的子程序也會結束（\(elapsed(since: t))）") }
    else { check(false, "逾時＋忽略 SIGTERM（\(String(describing: stubborn))）") }

    // 系統框架會在第一次用到時開幾個常駐描述子：先暖身一輪再量基準。真洩漏是每次呼叫各留一組，第二輪一定會增加
    for _ in 0..<20 { _ = try await CVProcess.run(sh, ["-c", "printf ok"], timeout: 300) }
    try? await Task.sleep(nanoseconds: 500_000_000)
    let before = openFDs()
    for _ in 0..<20 { _ = try await CVProcess.run(sh, ["-c", "printf ok"], timeout: 300) }
    let fast = try await CVProcess.run(sh, ["-c", "printf ok"], timeout: 30)
    check(fast.stdoutText == "ok", "沒逾時的照常回傳結果")
    // 容許 +2：系統框架偶爾會晚開一個常駐管線（兩端各一個，不同次執行 inode 相同）；真洩漏是每次呼叫一組，20 次至少 +40
    for _ in 0..<20 where openFDs() > before + 2 { try? await Task.sleep(nanoseconds: 100_000_000) }
    check(openFDs() <= before + 2, "設了逾時的呼叫結束後立刻釋放管線，不等逾時時間到（描述子 \(before) → \(openFDs())）")

    // 子程序已正常結束、孫程序佔著管線的寬限期間逾時：仍是成功，不能誤報逾時
    let late = try? await CVProcess.run(sh, ["-c", "sleep 8 & printf ok"], timeout: 1)
    check(late?.stdoutText == "ok", "已結束後才到的逾時不會把成功結果丟掉")

    // 寬限期間取消：不等滿 5 秒寬限
    t = Date()
    let graceTask = Task { try await CVProcess.run(sh, ["-c", "sleep 8 & printf ok"]) }
    try? await Task.sleep(nanoseconds: 300_000_000)
    graceTask.cancel()
    let graceErr = await expectError { _ = try await graceTask.value }
    if case ConversionError.cancelled? = graceErr { check(Date().timeIntervalSince(t) < 2, "孫程序佔著管線時取消，0.5 秒內返回（\(elapsed(since: t))）") }
    else { check(false, "寬限期間取消應丟出 cancelled（\(String(describing: graceErr))）") }
}

print("Office 執行器（OTProcess）")
do {
    func alive(_ marker: String) -> Bool {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep"); p.arguments = ["-f", marker]
        p.standardOutput = FileHandle.nullDevice; try? p.run(); p.waitUntilExit(); return p.terminationStatus == 0
    }
    let marker = "sleep 38.\(getpid())"
    let ok = try await OTProcess.run(sh, ["-c", "printf hi; printf no >&2"], timeout: 10)
    check(ok.stdoutText == "hi" && ok.stderrText == "no" && ok.status == 0, "一般執行回傳輸出")
    var t = Date()
    let to = await expectError { _ = try await OTProcess.run(sh, ["-c", "sh -c 'trap \"\" TERM; \(marker)' & wait"], timeout: 1) }
    for _ in 0..<30 where alive(marker) { try? await Task.sleep(nanoseconds: 100_000_000) }
    check(to is OTEngineError && !alive(marker), "逾時時忽略 SIGTERM 的孫程序也被終止（\(elapsed(since: t))）")
    t = Date()
    let task = Task { try await OTProcess.run(sh, ["-c", "\(marker) & wait"], timeout: 60) }
    try? await Task.sleep(nanoseconds: 400_000_000)
    task.cancel()
    let c = await expectError { _ = try await task.value }
    for _ in 0..<30 where alive(marker) { try? await Task.sleep(nanoseconds: 100_000_000) }
    if case ConversionError.cancelled? = c { check(!alive(marker), "取消時孫程序一起終止（\(elapsed(since: t))）") }
    else { check(false, "取消應丟出 cancelled（\(String(describing: c))）") }
    if alive(marker) { _ = try? await CVProcess.run("/usr/bin/pkill", ["-f", marker]) }
}

print("LibreOffice 參數")
do {
    let args = CVExternalTools.sofficeArguments(input: "/x/in.docx", outDir: "/x/out", formatID: "pdf", profileDir: "/tmp/設定 檔")
    check(args.first == "-env:UserInstallation=file:///tmp/%E8%A8%AD%E5%AE%9A%20%E6%AA%94/", "設定檔路徑有 URL 編碼（\(args.first ?? "")）")
    check(args.contains("--nolockcheck") && args.contains("--invisible"), "旗標與 Office 工具那份一致")
    let small = CVExternalTools.timeout(for: URL(fileURLWithPath: "/nonexistent"))
    check(small == 180, "文件工具逾時最少 3 分鐘（\(Int(small)) 秒）")
}

print(failures == 0 ? "全部通過" : "\(failures) 項失敗")
exit(failures == 0 ? 0 : 1)

final class LineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}
