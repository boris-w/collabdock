import Foundation
import Testing
@testable import CollabDockCore

/// SPEC（实现前为红）：续聊的 Lody 会话已被归档时，先恢复再续聊。
///
/// 真实复现（2026-12-03）：第 2 轮「续聊原会话」失败，报
/// `Session <id> is archived. Restore it before chatting.` —— 用户习惯在 Lody 里归档已结束的会话，
/// 而 `lody session chat` 拒绝往归档会话发消息。
///
/// 约定：
/// - 续聊前先 `lody session show <id> --json`，`session.isArchived == true` 时先 `lody session restore <id> --json` 再 chat；
///   stdout 里 JSON 之前可能夹着 `[ws] Remote Streams transport attached` 这类非 JSON 行，要能容忍。
/// - 恢复失败：改为新开一个 Lody 会话，发复审模板；结果标记 `fellBackToNewSession`。
/// - show 失败或解析不了：照常 chat，不因检查失败而阻塞。
/// - chat 仍报 archived（竞态）：恢复后再 chat 一次，只重试一次。
/// - 所有调用都带显式会话 ID（不带 ID 时 lody 会回退到 `LODY_SESSION_ID`），在中性目录启动、剥离宿主变量。
/// - 首轮审查、新开会话策略不调用 show / restore。
@Suite("E2E SPEC — continuing an archived Lody session restores it first", .serialized)
struct ArchivedLodySessionE2ETests {
    static let sessionID = "11111111-2222-4333-8444-555555555555"
    static let newSessionID = "22222222-3333-4444-8555-666666666666"
    static let transportNoise = "[ws] Remote Streams transport attached"

    static func showJSON(archived: Bool, id: String = sessionID) -> String {
        #"{"ok":true,"workspace":{"id":"ws-1"},"session":{"id":"\#(id)","isArchived":\#(archived),"status":{"type":"idle"}},"historyCount":4}"#
    }
    static func dispatchedJSON(_ id: String) -> String {
        #"{"ok":true,"sessionId":"\#(id)","status":"running"}"#
    }
    static let archivedError = #"{"ok":false,"error":"Session \#(sessionID) is archived. Restore it before chatting."}"#

    private struct Sandbox {
        let root: URL
        let neutral: URL
        let project: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("collabdock-e2e-archived-\(UUID().uuidString)", isDirectory: true)
            neutral = root.appendingPathComponent("neutral-cwd", isDirectory: true)
            project = root.appendingPathComponent("backend", isDirectory: true)
            try FileManager.default.createDirectory(at: neutral, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private func item() -> CollaborationItem {
        CollaborationItem(
            id: "github:acme/backend#7:reviewRequested:bbbbbbb",
            platform: .github,
            itemKind: .pullRequest,
            scope: "acme/backend",
            externalRef: "#7",
            title: "feat: add ttl",
            url: URL(string: "https://github.com/acme/backend/pull/7")!,
            author: "alice",
            triggeredBy: "alice",
            triggerKind: .reviewRequested,
            payload: .codeChange(CodeChangePayload(
                repository: "acme/backend", number: 7, baseRef: "main", headRef: "feat/cache",
                headSHA: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", additions: 1, deletions: 0, changedFiles: 1
            )),
            reviewRound: 2
        )
    }

    private func previous(sessionID: String = sessionID) -> PreviousReviewContext {
        PreviousReviewContext(
            previousItemID: "github:acme/backend#7:reviewRequested:aaaaaaa",
            reviewedHeadSHA: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            reviewedAt: Date(timeIntervalSince1970: 1_800_000_000),
            engine: .lody,
            sessionID: sessionID,
            reviewRound: 1
        )
    }

    private func request(
        _ continuity: ReviewContinuityMode,
        previous: PreviousReviewContext?,
        sandbox: Sandbox,
        cli: ScriptedLodyCLI
    ) -> AgentRunRequest {
        AgentRunRequest(
            item: item(),
            plan: ExecutionPlan(
                engine: .lody, model: "default", launchMode: .nativeBackgroundSession,
                continuityMode: continuity, previousReview: previous
            ),
            preset: TaskPreset.defaults[0],
            workspace: PreparedWorkspaceContext(workspaceURL: sandbox.project),
            environment: cli.environmentSnapshot()
        )
    }

    private func backend(_ sandbox: Sandbox, workspace: String = "ws-1") -> LodyBackend {
        LodyBackend(
            config: LodyConfig(workspace: workspace),
            catalog: LodyCatalogSnapshot(),
            worktreeManager: FakeWorktreeManager(),
            temporaryWorkingDirectory: sandbox.neutral
        )
    }

    private var followUpMessage: String {
        TaskPreset.defaultTemplate(for: .followUp, language: CoreL10n.currentLanguage)
            .replacingOccurrences(of: "{{pr_url}}", with: "https://github.com/acme/backend/pull/7")
    }

    // MARK: archived → restore → chat

    @Test("Archived session: show, restore, chat — in that order, each with the explicit session id, from the neutral cwd, env stripped")
    func archivedIsRestoredThenContinued() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let cli = try ScriptedLodyCLI(in: sandbox.root, responses: [
            "session show": [.init(stdout: [Self.transportNoise, Self.showJSON(archived: true)])],
            "session restore": [.init(stdout: [Self.transportNoise, #"{"ok":true}"#])],
            "session chat": [.init(stdout: [Self.dispatchedJSON(Self.sessionID)])]
        ])
        let progress = ProgressLog()

        let run = try await withHostEnvironment(RealWorldGuardsE2ETests.inheritedHostVariables) {
            try await backend(sandbox).execute(
                request(.continueSessionIncremental, previous: previous(), sandbox: sandbox, cli: cli),
                onProgress: { progress.append($0) }
            )
        }

        let calls = cli.calls
        #expect(calls.map(\.subcommand) == ["session show", "session restore", "session chat"])
        try #require(calls.count == 3, "expected show, restore, chat; got \(calls.map(\.subcommand))")
        for call in calls {
            #expect(call.argv.filter { $0 == Self.sessionID }.count == 1, "explicit id exactly once: \(call.argv)")
            #expect(call.workingDirectory == realPath(sandbox.neutral.path))
            let leaked = call.environmentKeys.intersection(RealWorldGuardsE2ETests.inheritedHostVariables.keys)
            #expect(leaked.isEmpty, "leaked to \(call.subcommand): \(leaked.sorted())")
        }
        #expect(calls[0].argv.contains("--json"))
        #expect(calls[1].argv.contains("--json"))
        #expect(calls[1].value(after: "--workspace") == "ws-1")
        #expect(run.sessionHandle?.sessionID == Self.sessionID)
        #expect(run.fellBackToNewSession == false)
        #expect(progress.all.contains(CoreL10n.string("The previous Lody session is archived; restoring it...")),
                "the user sees that the session is being restored: \(progress.all)")
    }

    @Test("Not archived: show, then chat (no restore)")
    func notArchivedChatsDirectly() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let cli = try ScriptedLodyCLI(in: sandbox.root, responses: [
            "session show": [.init(stdout: [Self.showJSON(archived: false)])],
            "session chat": [.init(stdout: [Self.dispatchedJSON(Self.sessionID)])]
        ])

        let run = try await backend(sandbox).execute(request(.continueSessionIncremental, previous: previous(), sandbox: sandbox, cli: cli))

        #expect(cli.calls.map(\.subcommand) == ["session show", "session chat"])
        #expect(run.sessionHandle?.sessionID == Self.sessionID)
        #expect(run.fellBackToNewSession == false)
    }

    // MARK: restore fails → new session

    @Test("Restore fails: fall back to a new Lody session with the follow-up template, flagged as a fallback")
    func restoreFailureFallsBackToNewSession() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let cli = try ScriptedLodyCLI(in: sandbox.root, responses: [
            "session show": [.init(stdout: [Self.showJSON(archived: true)])],
            "session restore": [.init(stdout: [#"{"ok":false,"error":"Session cannot be restored"}"#], exitCode: 1)],
            "session create": [.init(stdout: [Self.dispatchedJSON(Self.newSessionID)])]
        ])

        let run = try await backend(sandbox).execute(request(.continueSessionIncremental, previous: previous(), sandbox: sandbox, cli: cli))

        let calls = cli.calls
        #expect(calls.map(\.subcommand) == ["session show", "session restore", "session create"])
        let create = try #require(calls.last)
        #expect(Array(create.argv.prefix(3)) == ["session", "create", "--json"])
        #expect(!create.argv.contains(Self.sessionID), "the new session does not reference the old one")
        #expect(create.argv.last == followUpMessage, "the new session receives the follow-up template")
        #expect(create.workingDirectory == realPath(sandbox.neutral.path))
        #expect(run.sessionHandle?.sessionID == Self.newSessionID)
        #expect(run.fellBackToNewSession == true)
    }

    // MARK: the check never blocks

    @Test("Show fails or prints nothing parseable: continue with the chat as before",
          arguments: [
            ScriptedLodyCLI.Response(stdout: ["not json at all"]),
            ScriptedLodyCLI.Response(stdout: [#"{"ok":false,"error":"temporarily unavailable"}"#], exitCode: 1)
          ])
    func showProblemsDoNotBlock(showResponse: ScriptedLodyCLI.Response) async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let cli = try ScriptedLodyCLI(in: sandbox.root, responses: [
            "session show": [showResponse],
            "session chat": [.init(stdout: [Self.dispatchedJSON(Self.sessionID)])]
        ])

        let run = try await backend(sandbox).execute(request(.continueSessionIncremental, previous: previous(), sandbox: sandbox, cli: cli))

        #expect(cli.calls.map(\.subcommand) == ["session show", "session chat"])
        #expect(run.sessionHandle?.sessionID == Self.sessionID)
    }

    // MARK: race: archived between show and chat

    @Test("Chat still reports the session archived: restore and chat again, once")
    func archivedErrorOnChatRetriesOnce() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let cli = try ScriptedLodyCLI(in: sandbox.root, responses: [
            "session show": [.init(stdout: [Self.showJSON(archived: false)])],
            "session chat": [
                .init(stdout: [Self.archivedError], exitCode: 1),
                .init(stdout: [Self.dispatchedJSON(Self.sessionID)])
            ],
            "session restore": [.init(stdout: [#"{"ok":true}"#])]
        ])

        let run = try await backend(sandbox).execute(request(.continueSessionIncremental, previous: previous(), sandbox: sandbox, cli: cli))

        #expect(cli.calls.map(\.subcommand) == ["session show", "session chat", "session restore", "session chat"])
        #expect(run.sessionHandle?.sessionID == Self.sessionID)
        #expect(run.fellBackToNewSession == false)
    }

    @Test("Only one retry: if chat is still refused after restoring, the error surfaces and nothing loops")
    func secondArchivedErrorSurfaces() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let cli = try ScriptedLodyCLI(in: sandbox.root, responses: [
            "session show": [.init(stdout: [Self.showJSON(archived: false)])],
            "session chat": [.init(stdout: [Self.archivedError], exitCode: 1)],
            "session restore": [.init(stdout: [#"{"ok":true}"#])]
        ])

        do {
            _ = try await backend(sandbox).execute(request(.continueSessionIncremental, previous: previous(), sandbox: sandbox, cli: cli))
            Issue.record("expected the second refusal to surface")
        } catch {
            #expect(error.localizedDescription.contains("archived"), "\(error.localizedDescription)")
        }
        #expect(cli.calls.map(\.subcommand) == ["session show", "session chat", "session restore", "session chat"])
    }

    @Test("Chat refused as archived and restore fails: fall back to a new session")
    func archivedErrorThenRestoreFailureFallsBack() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let cli = try ScriptedLodyCLI(in: sandbox.root, responses: [
            "session show": [.init(stdout: [Self.showJSON(archived: false)])],
            "session chat": [.init(stdout: [Self.archivedError], exitCode: 1)],
            "session restore": [.init(stdout: [#"{"ok":false,"error":"Session cannot be restored"}"#], exitCode: 1)],
            "session create": [.init(stdout: [Self.dispatchedJSON(Self.newSessionID)])]
        ])

        let run = try await backend(sandbox).execute(request(.continueSessionIncremental, previous: previous(), sandbox: sandbox, cli: cli))

        #expect(cli.calls.map(\.subcommand) == ["session show", "session chat", "session restore", "session create"])
        #expect(run.sessionHandle?.sessionID == Self.newSessionID)
        #expect(run.fellBackToNewSession == true)
    }

    // MARK: not affected

    @Test("First reviews and new-session strategies never call show or restore",
          arguments: [ReviewContinuityMode.freshSessionFull, .freshSessionIncremental])
    func freshSessionsSkipTheCheck(continuity: ReviewContinuityMode) async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let cli = try ScriptedLodyCLI(in: sandbox.root, responses: [
            "session create": [.init(stdout: [Self.dispatchedJSON(Self.newSessionID)])]
        ])
        let prev: PreviousReviewContext? = continuity == .freshSessionFull ? nil : previous()

        let run = try await backend(sandbox).execute(request(continuity, previous: prev, sandbox: sandbox, cli: cli))

        #expect(cli.calls.map(\.subcommand) == ["session create"])
        #expect(run.fellBackToNewSession == false, "a planned new session is not a fallback")
    }

    @Test("SPEC (safety): a blank previous session id never runs show / restore (lody would fall back to LODY_SESSION_ID)")
    func blankSessionIDNeverChecks() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let cli = try ScriptedLodyCLI(in: sandbox.root, responses: [
            "session create": [.init(stdout: [Self.dispatchedJSON(Self.newSessionID)])]
        ])

        _ = try await withHostEnvironment(RealWorldGuardsE2ETests.inheritedHostVariables) {
            try await backend(sandbox).execute(request(.continueSessionIncremental, previous: previous(sessionID: "   "), sandbox: sandbox, cli: cli))
        }

        let subcommands = cli.calls.map(\.subcommand)
        #expect(!subcommands.contains("session show"))
        #expect(!subcommands.contains("session restore"))
        #expect(!subcommands.contains("session chat"))
    }
}
