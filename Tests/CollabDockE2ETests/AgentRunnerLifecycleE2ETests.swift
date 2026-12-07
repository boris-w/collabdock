import Foundation
import Testing
@testable import CollabDockCore

@Suite("E2E — agent process lifecycle: failure reporting and user cancellation", .serialized)
struct AgentRunnerLifecycleE2ETests {
    private func makeWorkspace() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("collabdock-e2e-run-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func item() -> CollaborationItem {
        CollaborationItem(
            id: "github:acme/backend#7:reviewRequested:abc1234",
            platform: .github,
            itemKind: .pullRequest,
            scope: "acme/backend",
            externalRef: "#7",
            title: "feat: add ttl",
            url: URL(string: "https://github.com/acme/backend/pull/7")!,
            author: "alice",
            triggeredBy: "alice",
            triggerKind: .reviewRequested,
            payload: .codeChange(
                CodeChangePayload(
                    repository: "acme/backend", number: 7, baseRef: "main", headRef: "feat/cache",
                    headSHA: "abc1234", additions: 1, deletions: 0, changedFiles: 1
                )
            )
        )
    }

    private func lodyPlan() -> ExecutionPlan {
        ExecutionPlan(engine: .lody, model: "default", launchMode: .nativeBackgroundSession)
    }

    @Test("An expired Lody login is reported with the raw reason and a login hint instead of a bare exit code")
    func cliFailureIsReported() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let fake = try FakeAgentCLI(
            in: workspace,
            name: "lody",
            stdoutLines: [],
            exitCode: 1,
            stderr: "Error: token expired, please run lody login"
        )

        do {
            _ = try await AgentSessionRunner().run(
                item: item(),
                plan: lodyPlan(),
                preset: TaskPreset.defaults[0],
                workspaceURL: workspace,
                environmentSnapshot: fake.environmentSnapshot(engine: .lody),
                lodyConfig: LodyConfig(),
                lodyWorkspaceTarget: .preparedLocalPath(workspace.path),
                cancellationToken: ProcessCancellationToken(),
                onProgress: { _ in }
            )
            Issue.record("expected the run to fail")
        } catch let error as AgentRunnerError {
            guard case .processFailed(let code, let detail) = error else {
                Issue.record("expected processFailed, got \(error)"); return
            }
            #expect(code == 1)
            #expect(detail.contains("token expired"))
            #expect(detail.contains("lody@latest login"))
        }
    }

    @Test("Neither lody nor npx on PATH: the dispatch fails fast with an actionable error")
    func missingBinary() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let env = EnvironmentSnapshot(
            resolvedPATH: workspace.path, // 空目录：找不到 lody 也找不到 npx
            git: CLIProbeStatus(name: "git", isInstalled: true, executablePath: "/usr/bin/git"),
            gh: CLIProbeStatus(name: "gh", isInstalled: false),
            engines: [:],
            githubAuth: GitHubAuthSnapshot(isAuthenticated: false),
            discoveredModels: [:]
        )

        await #expect(throws: AgentRunnerError.self) {
            _ = try await AgentSessionRunner().run(
                item: item(),
                plan: lodyPlan(),
                preset: TaskPreset.defaults[0],
                workspaceURL: workspace,
                environmentSnapshot: env,
                lodyConfig: LodyConfig(),
                lodyWorkspaceTarget: .preparedLocalPath(workspace.path),
                cancellationToken: ProcessCancellationToken(),
                onProgress: { _ in }
            )
        }
    }

    /// 真实 CLI（lody 走 node / npx）会派生子进程并继承 stdout。用户点「中止」后，整个进程树都必须结束，
    /// 且 run 要在几秒内以 `.cancelled` 返回，而不是等到子进程自己退出、管道关闭才返回。
    @Test(
        "Cancelling kills the whole agent process tree and returns promptly",
        .timeLimit(.minutes(1))
    )
    func cancellationKillsProcessTree() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let fake = try FakeAgentCLI(
            in: workspace,
            name: "lody",
            stdoutLines: [#"{"ok":true,"sessionId":"lody-cancel","status":"running"}"#],
            hangSeconds: 20
        )
        let token = ProcessCancellationToken()
        let runItem = item()
        let snapshot = fake.environmentSnapshot(engine: .lody)
        let target = LodyWorkspaceTarget.preparedLocalPath(workspace.path)
        let plan = lodyPlan()

        let task = Task {
            try await AgentSessionRunner().run(
                item: runItem,
                plan: plan,
                preset: TaskPreset.defaults[0],
                workspaceURL: workspace,
                environmentSnapshot: snapshot,
                lodyConfig: LodyConfig(),
                lodyWorkspaceTarget: target,
                cancellationToken: token,
                onProgress: { _ in }
            )
        }

        // 等假 CLI 真正跑起来（含它派生的子进程）
        for _ in 0..<100 where fake.recordedPID("child_pid") == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let agentPID = try #require(fake.recordedPID())
        let childPID = try #require(fake.recordedPID("child_pid"))
        #expect(isProcessAlive(agentPID) && isProcessAlive(childPID), "fake agent should be running before cancel")

        let cancelledAt = Date()
        token.cancel()
        let outcome = await task.result
        let elapsed = Date().timeIntervalSince(cancelledAt)

        switch outcome {
        case .success:
            Issue.record("a cancelled run must not succeed")
        case .failure(let error):
            guard case AgentRunnerError.cancelled = error else {
                Issue.record("expected AgentRunnerError.cancelled, got \(error)"); break
            }
        }
        #expect(elapsed < 5, "run returned \(Int(elapsed))s after cancel; expected < 5s")
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(!isProcessAlive(agentPID), "agent process \(agentPID) still alive")
        #expect(!isProcessAlive(childPID), "agent child process \(childPID) still alive (orphaned)")
        if isProcessAlive(childPID) { kill(childPID, SIGKILL) }
    }

    /// SPEC（CI 偶发失败 d116046 暴露）：Foundation 的 `Process` 让 CLI 自成进程组，`terminate()` 会连同子进程一起结束；
    /// 但只要 CLI 自己先退出（被单独的 SIGTERM 杀掉，或像 npx 那样正常退出却留下后代进程），
    /// 再调 `terminate()` 就什么都不做——留下的子进程继续占着 stdout，run 要等它自己结束才返回。
    /// 「停止」必须结束这次运行的整个进程组，不论 CLI 本身是否还在。
    @Test(
        "Cancelling after the CLI itself exited still kills the child it left holding the output pipe",
        .timeLimit(.minutes(1))
    )
    func cancellationKillsLeftoverChildAfterCLIExited() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let fake = try FakeAgentCLI(
            in: workspace,
            name: "lody",
            stdoutLines: [#"{"ok":true,"sessionId":"lody-cancel","status":"running"}"#],
            leftoverChildSeconds: 20
        )
        let token = ProcessCancellationToken()
        let runItem = item()
        let snapshot = fake.environmentSnapshot(engine: .lody)
        let target = LodyWorkspaceTarget.preparedLocalPath(workspace.path)
        let plan = lodyPlan()

        let task = Task {
            try await AgentSessionRunner().run(
                item: runItem,
                plan: plan,
                preset: TaskPreset.defaults[0],
                workspaceURL: workspace,
                environmentSnapshot: snapshot,
                lodyConfig: LodyConfig(),
                lodyWorkspaceTarget: target,
                cancellationToken: token,
                onProgress: { _ in }
            )
        }

        // 等假 CLI 派生出子进程，并且 CLI 自己已经退出（子进程仍占着 stdout，run 还卡在读输出）
        for _ in 0..<100 where fake.recordedPID("child_pid") == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let agentPID = try #require(fake.recordedPID())
        let childPID = try #require(fake.recordedPID("child_pid"))
        defer { if isProcessAlive(childPID) { kill(childPID, SIGKILL) } }
        for _ in 0..<100 where isProcessAlive(agentPID) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(!isProcessAlive(agentPID), "precondition: the fake CLI itself should have exited")
        try #require(isProcessAlive(childPID), "precondition: the child it left should still be running")

        let cancelledAt = Date()
        token.cancel()
        let outcome = await task.result
        let elapsed = Date().timeIntervalSince(cancelledAt)

        switch outcome {
        case .success:
            Issue.record("a cancelled run must not succeed")
        case .failure(let error):
            guard case AgentRunnerError.cancelled = error else {
                Issue.record("expected AgentRunnerError.cancelled, got \(error)"); break
            }
        }
        #expect(elapsed < 5, "run returned \(Int(elapsed))s after cancel; expected < 5s")
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(!isProcessAlive(childPID), "leftover child process \(childPID) still alive after cancel")
    }
}
