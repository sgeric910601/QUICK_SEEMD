import Foundation

/// 執行外部指令（afconvert、ditto、tar、ffmpeg…），支援取消與逐行輸出。
enum CVProcess {
    struct Output: Sendable {
        let status: Int32
        let stdout: Data
        let stderr: Data

        var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
        var stderrText: String { String(decoding: stderr, as: UTF8.self) }
        var succeeded: Bool { status == 0 }
    }

    /// 執行指令並等待結束。取消 Task 或超過 `timeout` 秒時會終止子程序（先 SIGTERM，2 秒後仍在就 SIGKILL）。
    /// 輸出用 dispatch 事件讀取，不佔住執行緒：子程序結束後若管線被它留下的孫程序佔著，最多再等 5 秒就關掉管線返回。
    /// - Parameters:
    ///   - stdoutFile: 若提供，stdout 直接寫入這個檔案（例如 gzip -dc）。
    ///   - timeout: nil 代表不限時間（轉長影片等合法地很久的工作）。
    ///   - onStdoutLine: 逐行回呼（例如 ffmpeg -progress）。
    static func run(
        _ executable: String,
        _ arguments: [String],
        environment: [String: String]? = nil,
        currentDirectory: URL? = nil,
        stdoutFile: URL? = nil,
        timeout: TimeInterval? = nil,
        onStdoutLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        process.standardInput = FileHandle.nullDevice

        let errPipe = Pipe()
        var outPipe: Pipe?
        var outFileHandle: FileHandle?
        if let stdoutFile {
            FileManager.default.createFile(atPath: stdoutFile.path, contents: nil)
            guard let handle = try? FileHandle(forWritingTo: stdoutFile) else {
                throw ConversionError.writeFailed(stdoutFile.lastPathComponent)
            }
            outFileHandle = handle
            process.standardOutput = handle
        } else {
            outPipe = Pipe()
            process.standardOutput = outPipe
        }
        process.standardError = errPipe

        let job = CVProcessJob(process: process, tool: (executable as NSString).lastPathComponent,
                               outPipe: outPipe, errPipe: errPipe, outFile: outFileHandle, onStdoutLine: onStdoutLine)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Output, Error>) in
                job.start(cont, timeout: timeout)
            }
        } onCancel: {
            job.stop(.cancelled)
        }
    }

    /// 執行並在失敗時丟出含 stderr 的錯誤。
    @discardableResult
    static func runChecked(
        _ executable: String,
        _ arguments: [String],
        toolName: String? = nil,
        environment: [String: String]? = nil,
        currentDirectory: URL? = nil,
        stdoutFile: URL? = nil,
        timeout: TimeInterval? = nil,
        onStdoutLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> Output {
        let output = try await run(executable, arguments, environment: environment, currentDirectory: currentDirectory,
                                   stdoutFile: stdoutFile, timeout: timeout, onStdoutLine: onStdoutLine)
        guard output.succeeded else {
            let message = output.stderrText.isEmpty ? output.stdoutText : output.stderrText
            throw ConversionError.toolFailed(tool: toolName ?? (executable as NSString).lastPathComponent, message: message)
        }
        return output
    }
}

/// 一次執行的狀態。可變狀態只在 `queue`（序列佇列）上讀寫，讀取來源、結束通知、逾時、取消都排在同一個佇列。
private final class CVProcessJob: @unchecked Sendable {
    enum Stop { case cancelled, timedOut(TimeInterval) }

    private let queue = DispatchQueue(label: "CVProcess")
    private let process: Process
    private let tool: String
    private let outPipe: Pipe?
    private let errPipe: Pipe
    private let outFile: FileHandle?
    private let onStdoutLine: (@Sendable (String) -> Void)?

    private var cont: CheckedContinuation<CVProcess.Output, Error>?
    private var sources: [DispatchSourceRead] = []
    private var out = Data(), err = Data(), pending = Data()
    private var launched = false, exited = false, finished = false
    /// Foundation 的 Process 讓子程序自成一個 process group（group ID = 子程序 pid），可以連孫程序一起終止
    private var groupLeader = false
    private var stopReason: Stop?
    private var timer: DispatchWorkItem?

    init(process: Process, tool: String, outPipe: Pipe?, errPipe: Pipe, outFile: FileHandle?,
         onStdoutLine: (@Sendable (String) -> Void)?) {
        self.process = process
        self.tool = tool
        self.outPipe = outPipe
        self.errPipe = errPipe
        self.outFile = outFile
        self.onStdoutLine = onStdoutLine
    }

    func start(_ cont: CheckedContinuation<CVProcess.Output, Error>, timeout: TimeInterval?) {
        queue.async { [self] in
            self.cont = cont
            // 還沒啟動就被取消
            if stopReason != nil { return complete() }
            process.terminationHandler = { [self] _ in queue.async { self.didExit() } }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                finished = true
                try? outFile?.close()
                self.cont = nil
                return cont.resume(throwing: ConversionError.toolFailed(tool: tool, message: error.localizedDescription))
            }
            launched = true
            let pid = process.processIdentifier
            // 秒退的子程序可能已被回收（getpgid 失敗）但孫程序還在：group 還存在就表示號碼仍屬於它
            groupLeader = getpgid(pid) == pid || killpg(pid, 0) == 0
            if let outPipe { watch(outPipe, isStdout: true) }
            watch(errPipe, isStdout: false)
            if let timeout {
                // 結束時取消，否則計時器會把整個 job（含 Pipe 的描述子）留到逾時時間到
                let item = DispatchWorkItem { [weak self] in self?.stopOnQueue(.timedOut(timeout)) }
                timer = item
                queue.asyncAfter(deadline: .now() + max(0.1, timeout), execute: item)
            }
        }
    }

    func stop(_ reason: Stop) { queue.async { [self] in stopOnQueue(reason) } }

    private func stopOnQueue(_ reason: Stop) {
        guard !finished, stopReason == nil else { return }
        if exited {
            // 子程序已結束、只在等孫程序佔著的管線：逾時不算失敗；取消則不再等滿寬限
            guard case .cancelled = reason else { return }
            stopReason = reason
            terminateTree()
            queue.asyncAfter(deadline: .now() + 0.5) { [self] in complete() }
            return
        }
        stopReason = reason
        guard launched else { return }
        terminateTree()
    }

    /// 先 SIGTERM，2 秒後仍在的 SIGKILL。是 group leader 時對整個 group 送，孫程序（例如 pandoc 叫的 LaTeX）不會留在背景寫檔。
    /// group 裡還有程序時系統不會重用這個號碼，所以子程序結束後再對 group 送訊號不會誤殺別人。
    /// 自己呼叫 setsid／setpgid 脫離 group 的孫程序（常駐服務型）收不到，這是 process group 的本質限制。
    /// shortcut: group 清空後若 2 秒內 pid 繞回被重用，延遲的 SIGKILL 可能送錯；macOS 依序配號到 99999 才繞回，實務上不會發生，要根除需改 posix_spawn 自管行程。
    private func terminateTree() {
        let pid = process.processIdentifier
        if groupLeader {
            killpg(pid, SIGTERM)
            // 不抓 self：job 可能已經結束釋放，孫程序仍要收到 SIGKILL
            queue.asyncAfter(deadline: .now() + 2) { killpg(pid, SIGKILL) }
        } else {
            process.terminate()
            queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                if let self, !exited, process.isRunning { kill(pid, SIGKILL) }
            }
        }
    }

    /// 用自己 dup 出來的描述子讀（非阻塞），取消時由來源的 cancel handler 關閉，不會跟 Pipe 自己的關閉打架。
    private func watch(_ pipe: Pipe, isStdout: Bool) {
        let fd = dup(pipe.fileHandleForReading.fileDescriptor)
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [self, unowned source] in
            var buffer = [UInt8](repeating: 0, count: 65536)
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                received(Data(buffer[0..<n]), isStdout: isStdout)
            } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                close(source)
            }
        }
        source.setCancelHandler { Darwin.close(fd) }
        sources.append(source)
        source.resume()
    }

    private func received(_ chunk: Data, isStdout: Bool) {
        guard isStdout else { err.append(chunk); return }
        out.append(chunk)
        guard let onStdoutLine else { return }
        pending.append(chunk)
        while let nl = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<nl]
            pending.removeSubrange(pending.startIndex...nl)
            onStdoutLine(String(decoding: line, as: UTF8.self))
        }
    }

    private func close(_ source: DispatchSourceRead) {
        source.cancel()
        sources.removeAll { $0 === source }
        if exited && sources.isEmpty { complete() }
    }

    private func didExit() {
        exited = true
        if sources.isEmpty { return complete() }
        // 管線還開著：通常是子程序留下的孫程序佔著。被強制終止時不用再等輸出
        let grace: TimeInterval = stopReason == nil ? 5 : 0.5
        queue.asyncAfter(deadline: .now() + grace) { [self] in complete() }
    }

    private func complete() {
        guard !finished, let cont else { return }
        finished = true
        self.cont = nil
        timer?.cancel()
        timer = nil
        sources.forEach { $0.cancel() }
        sources = []
        if let onStdoutLine, !pending.isEmpty { onStdoutLine(String(decoding: pending, as: UTF8.self)) }
        pending = Data()
        process.terminationHandler = nil
        try? outFile?.close()
        switch stopReason {
        case .cancelled:
            cont.resume(throwing: ConversionError.cancelled)
        case .timedOut(let seconds):
            cont.resume(throwing: ConversionError.toolFailed(tool: tool, message: "執行逾時（超過 \(Int(seconds.rounded())) 秒），已終止。"))
        case nil:
            cont.resume(returning: CVProcess.Output(status: process.terminationStatus, stdout: out, stderr: err))
        }
    }
}
