import Foundation
import Testing
@testable import CollabDockCore

/// SPEC（实现前为红）：真实链路下的 👀 生命周期（ADR-010）——
/// 派发成功后加 👀 并记住它 → 你的 review 落到 GitHub → 状态对齐发现后精确删除 CollabDock 加的那一个。
@Suite("E2E SPEC — 👀 lifecycle: added on dispatch, removed once your review lands", .serialized, .enabled(if: GitSandbox.isGitAvailable))
struct StartReactionLifecycleE2ETests {
    private static let lodyOK = #"{"ok":true,"sessionId":"lody-sess-1","status":"running"}"#
    private static var reactionsPath: String { "/repos/\(PRScenario.repository)/issues/\(PRScenario.number)/reactions" }

    @Test("Dispatch records the 👀; your review after it is seen by the status query; the exact reaction is deleted")
    func lifecycle() async throws {
        let scenario = try await PRScenario.make()
        defer { scenario.sandbox.cleanup() }
        scenario.github.on("POST", Self.reactionsPath, json: #"{"id": 4242, "content": "eyes"}"#, status: 201)
        scenario.github.on("DELETE", "\(Self.reactionsPath)/4242", json: "", status: 204)
        let item = try #require(try await scenario.connector.poll(cursor: nil).candidates.first?.item)

        // 1. 派发 → 加 👀 并记住
        let neutral = scenario.sandbox.root.appendingPathComponent("neutral-cwd", isDirectory: true)
        try FileManager.default.createDirectory(at: neutral, withIntermediateDirectories: true)
        let fake = try FakeAgentCLI(in: scenario.sandbox.root, name: "lody", stdoutLines: [Self.lodyOK])
        let backend = LodyBackend(catalog: LodyCatalogSnapshot(), worktreeManager: scenario.worktreeManager, temporaryWorkingDirectory: neutral)
        let store = try SQLiteTaskStore(databasePath: scenario.sandbox.root.appendingPathComponent("db.sqlite").path)
        let service = ReviewExecutionService(backend: backend, store: store, reactor: scenario.connector)
        let outcome = try await service.execute(ReviewExecutionRequest(
            item: item,
            plan: ExecutionPlan(engine: .lody, model: "default", launchMode: .nativeBackgroundSession, useIsolatedWorktree: true),
            preset: TaskPreset.defaults[0],
            ticket: ExecutionRunTicket(itemID: item.id),
            preferredLocalPath: scenario.sandbox.userRepo.path,
            environment: fake.environmentSnapshot(engine: .lody),
            addStartReaction: true
        ))
        guard case .backgroundDispatched(var tracked, _, _, _) = outcome else {
            Issue.record("expected the review to be dispatched, got \(outcome)"); return
        }
        let record = try #require(tracked.startReaction)
        #expect(record.reactionID == 4242)
        #expect(record.collectionURL.path == Self.reactionsPath)
        #expect(try await store.loadAllItems().first { $0.id == item.id }?.startReaction == record)

        // 2. 你的 review 落到 GitHub（在 👀 之后），状态对齐读到它
        let submitted = ISO8601DateFormatter().string(from: record.addedAt.addingTimeInterval(120))
        scenario.github.on("POST", "/graphql", json: """
        {"data":{"viewer":{"login":"\(PRScenario.reviewer)"},"pr0":{"pullRequest":{"state":"OPEN","merged":false,"headRefOid":"\(scenario.headSHA)",
          "reviews":{"nodes":[{"state":"COMMENTED","submittedAt":"\(submitted)","author":{"login":"\(PRScenario.reviewer)"},"commit":{"oid":"\(scenario.headSHA)"}}]},
          "comments":{"nodes":[]}}}}}
        """)
        tracked.remoteSessionStatus = .completed
        let batch = try await scenario.connector.fetchPRStatusSnapshots(targets: PRStateReconciler.targets(in: [tracked]))
        let toRemove = PRStateReconciler.startReactionRemovals(for: [tracked], snapshots: batch.snapshots, viewerLogin: batch.viewerLogin ?? "")
        #expect(toRemove == [tracked.id])

        // 3. 精确删除 CollabDock 加的那个 👀
        #expect(await scenario.connector.removeReaction(record, for: tracked) == .removed)
        let deletes = scenario.github.requests.filter { $0.method == "DELETE" }
        #expect(deletes.map(\.path) == ["\(Self.reactionsPath)/4242"])
        #expect(deletes.first?.headers["Authorization"]?.contains(PRScenario.token) == true)
    }
}
