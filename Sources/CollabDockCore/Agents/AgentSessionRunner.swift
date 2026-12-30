import Foundation

public struct AgentRunResult: Sendable {
    public let output: ExecutionOutput?
    public let sessionHandle: AgentSessionHandle?
    public let rawOutputText: String
    public let wasBackgroundDispatched: Bool
    public let usage: AgentUsageMetrics?
    public let durationSeconds: Double
    /// 续聊原 Lody 会话因已归档且恢复失败而回退为新开会话时为 `true`
    public let fellBackToNewSession: Bool

    public init(
        output: ExecutionOutput?,
        sessionHandle: AgentSessionHandle?,
        rawOutputText: String,
        wasBackgroundDispatched: Bool = false,
        usage: AgentUsageMetrics? = nil,
        durationSeconds: Double = 0,
        fellBackToNewSession: Bool = false
    ) {
        self.output = output
        self.sessionHandle = sessionHandle
        self.rawOutputText = rawOutputText
        self.wasBackgroundDispatched = wasBackgroundDispatched
        self.usage = usage
        self.durationSeconds = durationSeconds
        self.fellBackToNewSession = fellBackToNewSession
    }
}

public enum AgentRunnerError: Error, LocalizedError {
    case executableNotFound(String)
    case processFailed(exitCode: Int32, stderr: String)
    case cancelled
    case unparseableOutput(String)

    public var errorDescription: String? {
        switch self {
        case .executableNotFound(let name):
            if name == "lody" {
                return CoreL10n.string("lody CLI or npx not found. Install Node.js (with npx) or global lody CLI and retry.")
            }
            return CoreL10n.format("Executable not found: %@. Check installation status in Settings → Lody.", name)
        case .processFailed(let code, let stderr):
            let brief = String(stderr.trimmingCharacters(in: .whitespacesAndNewlines).prefix(220))
            return CoreL10n.format("AI process exited with error (code %lld): %@", Int(code), brief)
        case .cancelled:
            return CoreL10n.string("Review cancelled by user")
        case .unparseableOutput(let sample):
            return CoreL10n.format("Could not parse structured output (raw text kept): %@", String(sample.prefix(160)))
        }
    }
}

/// 线程安全的可取消进程控制器（用于菜单栏实时「中止」正在运行的 AI 进程组）
public final class ProcessCancellationToken: @unchecked Sendable {
    private static let sigkillGraceInterval: DispatchTimeInterval = .milliseconds(1_500)

    private struct KillTarget {
        let pgid: pid_t?
        let process: Process
        let generation: UInt64
    }

    private let lock = NSLock()
    private var process: Process?
    private var processGroupID: pid_t?
    private var generation: UInt64 = 0
    private var didInitiateKill = false
    private var isCancelledFlag = false

    public init() {}

    /// 绑定本次运行的子进程；若调用方在 `process.run()` 之后绑定，同时记录进程组 ID。
    public func bind(_ process: Process) {
        let target: KillTarget? = lock.withLock {
            self.process = process
            self.processGroupID = nil
            self.didInitiateKill = false
            self.generation &+= 1

            let pid = process.processIdentifier
            if pid > 0 {
                self.processGroupID = Self.resolveProcessGroupID(for: pid)
            }
            guard self.isCancelledFlag, (self.processGroupID != nil || pid > 0) else {
                return nil
            }
            self.didInitiateKill = true
            return KillTarget(
                pgid: self.processGroupID,
                process: process,
                generation: self.generation
            )
        }
        if let target {
            terminateProcessGroup(target)
        }
    }

    /// 在 `process.run()` 成功后立即记录其进程组 ID（`getpgid(pid)`）；
    /// 若在 `bind` 与 `process.run()` 之间已取消，立刻中止整个进程组。
    public func recordStartedProcess(_ process: Process) {
        let target: KillTarget? = lock.withLock {
            guard self.process === process else { return nil }
            let pid = process.processIdentifier
            if pid > 0 {
                self.processGroupID = Self.resolveProcessGroupID(for: pid)
            }
            guard self.isCancelledFlag, !self.didInitiateKill else {
                return nil
            }
            self.didInitiateKill = true
            return KillTarget(
                pgid: self.processGroupID,
                process: process,
                generation: self.generation
            )
        }
        if let target {
            terminateProcessGroup(target)
        }
    }

    /// 进程及输出管道读取完成后解绑，防止结束后再次 `cancel()` 或延时 SIGKILL 误伤已被复用的 pgid。
    public func unbind(_ process: Process) {
        lock.withLock {
            guard self.process === process else { return }
            self.process = nil
            self.processGroupID = nil
            self.didInitiateKill = false
            self.generation &+= 1
        }
    }

    public func cancel() {
        let target: KillTarget? = lock.withLock {
            self.isCancelledFlag = true
            guard let active = self.process, !self.didInitiateKill else {
                return nil
            }
            let pid = active.processIdentifier
            if self.processGroupID == nil, pid > 0 {
                self.processGroupID = Self.resolveProcessGroupID(for: pid)
            }
            // 若 cancel 发生在 bind 之后、process.run() 之前（pid 仍为 0），留待 recordStartedProcess 立刻补杀
            guard self.processGroupID != nil || pid > 0 else {
                return nil
            }
            self.didInitiateKill = true
            return KillTarget(
                pgid: self.processGroupID,
                process: active,
                generation: self.generation
            )
        }
        if let target {
            terminateProcessGroup(target)
        }
    }

    public var isCancelled: Bool {
        lock.withLock { isCancelledFlag }
    }

    private func terminateProcessGroup(_ target: KillTarget) {
        if let pgid = target.pgid, Self.isSafeForeignProcessGroup(pgid) {
            _ = killpg(pgid, SIGTERM)
            scheduleSigkillEscalation(pgid: pgid, generation: target.generation)
            return
        }
        // 兜底：若无法确认与宿主进程组隔离，仅终止该子进程自身，绝不向宿主进程组发信号
        if target.process.isRunning {
            target.process.terminate()
        }
    }

    private func scheduleSigkillEscalation(pgid: pid_t, generation expectedGeneration: UInt64) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + Self.sigkillGraceInterval
        ) { [weak self] in
            guard let self else { return }
            let stillActive: Bool = self.lock.withLock {
                self.generation == expectedGeneration && self.processGroupID == pgid
            }
            guard stillActive,
                  Self.isSafeForeignProcessGroup(pgid),
                  Self.isProcessGroupAlive(pgid) else {
                return
            }
            _ = killpg(pgid, SIGKILL)
        }
    }

    private static func resolveProcessGroupID(for pid: pid_t) -> pid_t? {
        guard pid > 0 else { return nil }
        let rawPGID = getpgid(pid)
        if rawPGID > 0 {
            return isSafeForeignProcessGroup(rawPGID) ? rawPGID : nil
        }
        // 极端竞态：CLI 在 process.run() 与 getpgid(pid) 之间已自行退出，
        // 但 Foundation Process 默认令其自成进程组（pgid == pid），残留后代仍在 pid 组中
        if isSafeForeignProcessGroup(pid), isProcessGroupAlive(pid) {
            return pid
        }
        return nil
    }

    private static func isSafeForeignProcessGroup(_ pgid: pid_t) -> Bool {
        pgid > 0 && pgid != getpgrp()
    }

    private static func isProcessGroupAlive(_ pgid: pid_t) -> Bool {
        guard pgid > 0 else { return false }
        if killpg(pgid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }
}

/// Lody 子进程流式调度执行器（强制剥离 GitHub 写 Token 与宿主会话变量、支持安全中止，关联 REQ-007, REQ-008, REQ-014）
public struct AgentSessionRunner: Sendable {
    public let lodyBackend: any ExecutionBackend

    public init(
        lodyBackend: any ExecutionBackend = LodyBackend()
    ) {
        self.lodyBackend = lodyBackend
    }

    /// 接受后端无关的 `AgentRunRequest` 并通过 Lody 后端执行
    public func run(
        _ request: AgentRunRequest,
        backend: (any ExecutionBackend)? = nil,
        onProgress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> AgentRunResult {
        let chosen = backend ?? lodyBackend
        return try await chosen.execute(request, onProgress: onProgress)
    }

    public func run(
        item: CollaborationItem,
        plan: ExecutionPlan,
        preset: TaskPreset,
        workspaceURL: URL,
        environmentSnapshot: EnvironmentSnapshot?,
        lodyConfig: LodyConfig,
        lodyCatalog: LodyCatalogSnapshot? = nil,
        lodyWorkspaceTarget: LodyWorkspaceTarget? = nil,
        cancellationToken: ProcessCancellationToken,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> AgentRunResult {
        let workspace = PreparedWorkspaceContext(workspaceURL: workspaceURL)
        let request = AgentRunRequest(
            item: item,
            plan: plan,
            preset: preset,
            workspace: workspace,
            environment: environmentSnapshot,
            cancellationToken: cancellationToken
        )
        let backend = LodyBackend(
            config: lodyConfig,
            catalog: lodyCatalog,
            workspaceTargetOverride: lodyWorkspaceTarget
        )
        return try await backend.execute(request, onProgress: onProgress)
    }

    // MARK: - Shared Subprocess Streaming & Environment Sanitization

    static func sanitizedEnvironment(from environmentSnapshot: EnvironmentSnapshot?) -> [String: String] {
        // 安全防线（REQ-008）：剥离 GitHub 写凭据与宿主会话环境变量，杜绝越权与会话串扰
        var sanitizedEnv = ProcessInfo.processInfo.environment
        if let resolvedPATH = environmentSnapshot?.resolvedPATH {
            sanitizedEnv["PATH"] = resolvedPATH
        }
        for key in [
            "GITHUB_TOKEN", "GH_TOKEN", "GH_ENTERPRISE_TOKEN",
            "ELECTRON_RUN_AS_NODE", "LODY_ELECTRON_BOOTSTRAP",
            "LODY_SESSION_ID", "LODY_WORKSPACE_SESSION_ID", "LODY_AGENT_SESSION_ID"
        ] {
            sanitizedEnv.removeValue(forKey: key)
        }
        for key in Array(sanitizedEnv.keys) where key.hasPrefix("ARIES_") {
            sanitizedEnv.removeValue(forKey: key)
        }
        return sanitizedEnv
    }

    struct StreamExecResult: Sendable {
        let exitCode: Int32
        let sessionID: String?
        let finalText: String?
        let usage: AgentUsageMetrics?
        let stdout: String
        let stderr: String
    }

    static func executeStreaming(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL,
        environment: [String: String],
        cancellationToken: ProcessCancellationToken,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> StreamExecResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = arguments
                process.currentDirectoryURL = workingDirectory
                process.environment = environment

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                cancellationToken.bind(process)
                defer {
                    cancellationToken.unbind(process)
                }

                if cancellationToken.isCancelled {
                    continuation.resume(throwing: AgentRunnerError.cancelled)
                    return
                }

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                cancellationToken.recordStartedProcess(process)

                final class Accumulator: @unchecked Sendable {
                    let lock = NSLock()
                    var sessionID: String?
                    var finalText: String?
                    var finalUsage: AgentUsageMetrics?
                    var latestStepUsage: AgentUsageMetrics?
                    var stdoutLines: [String] = []
                    var stderrData = Data()
                }
                let acc = Accumulator()
                let group = DispatchGroup()

                // 异步消费 stderr
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    acc.stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }

                // 逐行流式消费 stdout
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    let handle = stdoutPipe.fileHandleForReading
                    var buffer = Data()
                    while true {
                        let chunk = handle.availableData
                        if chunk.isEmpty { break }
                        buffer.append(chunk)
                        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                            let lineData = buffer[..<newlineIndex]
                            buffer.removeSubrange(...newlineIndex)
                            if let line = String(data: lineData, encoding: .utf8) {
                                let parsed = AgentStreamParser.parseLine(line)
                                acc.lock.lock()
                                acc.stdoutLines.append(line)
                                if let sid = parsed.sessionID, acc.sessionID == nil {
                                    acc.sessionID = sid
                                }
                                if let final = parsed.finalText {
                                    acc.finalText = final
                                }
                                if let u = parsed.usage {
                                    if parsed.isFinalUsage {
                                        acc.finalUsage = u
                                    } else {
                                        acc.latestStepUsage = u
                                    }
                                }
                                acc.lock.unlock()
                                if let hint = parsed.progressHint {
                                    onProgress(hint)
                                }
                            }
                        }
                    }
                    if !buffer.isEmpty, let tail = String(data: buffer, encoding: .utf8) {
                        let parsed = AgentStreamParser.parseLine(tail)
                        acc.lock.lock()
                        acc.stdoutLines.append(tail)
                        if let sid = parsed.sessionID, acc.sessionID == nil {
                            acc.sessionID = sid
                        }
                        if let final = parsed.finalText {
                            acc.finalText = final
                        }
                        if let u = parsed.usage {
                            if parsed.isFinalUsage {
                                acc.finalUsage = u
                            } else {
                                acc.latestStepUsage = u
                            }
                        }
                        acc.lock.unlock()
                    }
                    group.leave()
                }

                process.waitUntilExit()
                group.wait()

                let stderr = String(data: acc.stderrData, encoding: .utf8) ?? ""
                let result = StreamExecResult(
                    exitCode: process.terminationStatus,
                    sessionID: acc.sessionID,
                    finalText: acc.finalText,
                    usage: acc.finalUsage ?? acc.latestStepUsage,
                    stdout: acc.stdoutLines.joined(separator: "\n"),
                    stderr: stderr
                )
                continuation.resume(returning: result)
            }
        }
    }

    public struct ResolvedExecutionBinary: Equatable, Sendable {
        public let executablePath: String?
        public let usesNPXFallback: Bool

        public init(executablePath: String?, usesNPXFallback: Bool) {
            self.executablePath = executablePath
            self.usesNPXFallback = usesNPXFallback
        }
    }

    /// 面向 Lody 侧边栏优化的精简会话标题：PR 默认带可自定义前缀（默认 `🐱`），归属到项目下时去掉冗余仓库名
    public static func formatLodySessionTitle(
        item: CollaborationItem,
        hasDedicatedProject: Bool,
        prefix: String = LodyConfig.defaultSessionTitlePrefix
    ) -> String {
        let cleanTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = item.externalRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePrefix: String = (item.itemKind == .pullRequest)
            ? LodyConfig.sanitizedSessionTitlePrefix(prefix)
            : item.itemKind.shortLabel

        var parts: [String] = []
        if !effectivePrefix.isEmpty {
            parts.append(effectivePrefix)
        }
        if !hasDedicatedProject {
            let shortScope = item.scope.split(separator: "/").last.map(String.init) ?? item.scope
            if !shortScope.isEmpty {
                parts.append(shortScope)
            }
        }
        if !ref.isEmpty {
            parts.append(ref)
        }
        if !cleanTitle.isEmpty {
            parts.append(cleanTitle)
        }
        return parts.joined(separator: " ")
    }

    /// 统一解析 Lody 可执行路径（优先全局 `lody`，缺失时自动无感回退 `npx -y lody`，不受冷启动环境未就绪影响）
    public static func resolveExecutionBinary(
        engine: AgentEngine = .lody,
        probedPath: String?,
        resolvedPATH: String?,
        fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> ResolvedExecutionBinary {
        if let probedPath,
           !probedPath.hasSuffix("/npx"),
           !probedPath.hasSuffix(".app"),
           fileExists(probedPath) {
            return ResolvedExecutionBinary(executablePath: probedPath, usesNPXFallback: false)
        }
        if let directLody = findInPATH("lody", path: resolvedPATH, fileExists: fileExists) {
            return ResolvedExecutionBinary(executablePath: directLody, usesNPXFallback: false)
        }
        if let probedPath,
           probedPath.hasSuffix("/npx"),
           fileExists(probedPath) {
            return ResolvedExecutionBinary(executablePath: probedPath, usesNPXFallback: true)
        }
        if let npxPath = findInPATH("npx", path: resolvedPATH, fileExists: fileExists) {
            return ResolvedExecutionBinary(executablePath: npxPath, usesNPXFallback: true)
        }
        return ResolvedExecutionBinary(executablePath: nil, usesNPXFallback: false)
    }

    /// 从非零退出的 CLI stdout / stderr 中提取真实错误信息（兼容 `--json` 将 `{"ok":false,"error":"..."}` 输出到 stdout 且 stderr 为空的场景）
    public static func extractFailureMessage(
        stderr: String,
        stdout: String,
        engine: AgentEngine = .lody
    ) -> String {
        let jsonErr = extractJSONErrorString(from: stdout) ?? extractJSONErrorString(from: stderr)
        let rawDetail: String
        if let jsonErr, !jsonErr.isEmpty {
            rawDetail = jsonErr
        } else {
            let trimmedStderr = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedStderr.isEmpty {
                rawDetail = trimmedStderr
            } else {
                let tailLines = stdout
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .suffix(3)
                    .joined(separator: " ")
                rawDetail = tailLines.isEmpty ? CoreL10n.string("Subprocess produced no error output") : tailLines
            }
        }

        let lower = rawDetail.lowercased()
        if lower.contains("token is invalid")
            || lower.contains("token expired")
            || lower.contains("lody login")
            || lower.contains("not logged in")
            || lower.contains("unauthorized") {
            return CoreL10n.format("Lody CLI login expired. Run `npx -y lody@latest login` in Terminal, then click Retry. (%@)", rawDetail)
        }
        if lower.contains("local project branch not found") {
            return CoreL10n.format("Target branch ref not found in the local project. Check `git fetch` or switch to \"Project Directory\" and retry. (%@)", rawDetail)
        }
        return rawDetail
    }

    private static func extractJSONErrorString(from text: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline).reversed() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("{"), line.hasSuffix("}"),
                  let data = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                continue
            }
            if let err = obj["error"] as? String, !err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return err.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let errObj = obj["error"] as? [String: Any],
               let msg = errObj["message"] as? String, !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return msg.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let ok = obj["ok"] as? Bool, ok == false,
               let msg = obj["message"] as? String, !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return msg.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let res = obj["result"] as? [String: Any],
               let err = (res["error"] as? String) ?? (res["message"] as? String),
               !err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return err.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    static func findInPATH(
        _ name: String,
        path: String?,
        fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let defaultPath = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:\(home)/.local/bin:\(home)/.npm-global/bin:\(home)/.cargo/bin:/usr/bin:/bin"
        let searchPath = (path?.isEmpty == false) ? path! : defaultPath
        for dir in searchPath.split(separator: ":") {
            let full = "\(dir)/\(name)"
            if fileExists(full) {
                return full
            }
        }
        return nil
    }
}
