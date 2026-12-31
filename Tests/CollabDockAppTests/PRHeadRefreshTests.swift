import Foundation
import Testing
@testable import CollabDockApp
@testable import CollabDockCore

private actor HeadRefreshService: AriesTransport, ProcessRunner {
    private(set) var messages: [String] = []

    func run(executablePath: String, arguments: [String], environment: [String: String],
             timeoutSeconds: TimeInterval) async -> ProcessOutput {
        .init(exitCode: 0, stdout: String(repeating: "c", count: 40), stderr: "")
    }

    func request(_ body: Data) async throws -> Data {
        let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        switch object?["type"] as? String {
        case "fetch_agent_request":
            return Data(#"{"agent":{"id":"review-1","cwd":"/Users/dev/code/review","status":"idle"}}"#.utf8)
        case "send_agent_message_request":
            guard object?["agentId"] as? String == "review-1", let text = object?["text"] as? String else {
                throw AriesError.invalidResponse
            }
            messages.append(text)
            return Data(#"{"agentId":"review-1"}"#.utf8)
        default: throw AriesError.rejected
        }
    }
}

@MainActor
@Suite("Keep a pending PR current without restarting or losing its previous review")
struct PRHeadRefreshTests {
    private let reviewed = String(repeating: "a", count: 40)
    private let stale = String(repeating: "b", count: 40)
    private let latest = String(repeating: "c", count: 40)
    private let legacyErrors = [
        "无法在本地仓库或 Aries 会话目录中核实 PR 提交。请刷新 PR 并检查这两个目录。",
        "Could not verify the PR commit in the local repository or Aries session directory. Refresh the PR and check both paths."
    ]

    private func card(failure: String? = nil) -> CollaborationItem {
        var item = AppFixtures.prItem(sha: stale, status: failure == nil ? .pendingConfirmation : .failed)
        item.errorMessage = failure
        item.reviewRound = 2
        item.previousReview = PreviousReviewContext(previousItemID: "before", reviewedHeadSHA: reviewed,
            reviewedAt: Date(), engine: .aries, model: "original", sessionID: "review-1")
        item.suggestedPresetID = "code-review-general"
        item.suggestedModel = "original"
        return item
    }

    private func detail(sha: String, number: Int = 7) -> CollaborationItem {
        CollaborationItem(id: "manual-\(number)", platform: .github, itemKind: .pullRequest,
            scope: "acme/backend", externalRef: "#\(number)", title: "Updated title",
            url: URL(string: "https://github.com/acme/backend/pull/\(number)")!, author: "alice",
            triggeredBy: "bob", triggerKind: .reviewRequested, payload: .codeChange(
                CodeChangePayload(repository: "acme/backend", number: number, baseRef: "release",
                                  headRef: "feature", headSHA: sha, additions: 31, deletions: 2, changedFiles: 3)))
    }

    private func assertRefreshed(_ item: CollaborationItem, from old: CollaborationItem, to new: CollaborationItem) {
        #expect(item.id == old.id)
        #expect(item.status == .pendingConfirmation)
        #expect(item.reviewRound == old.reviewRound)
        #expect(item.previousReview == old.previousReview)
        #expect(item.suggestedModel == old.suggestedModel)
        #expect(item.suggestedPresetID == old.suggestedPresetID)
        #expect(item.triggerKind == old.triggerKind)
        #expect(item.triggeredBy == old.triggeredBy)
        #expect(item.title == new.title)
        #expect(item.payload == new.payload)
        #expect(item.errorMessage == nil)
        #expect(item.sessionHandle == nil)
    }

    @Test("A newer review request refreshes the pending card even when duplicate notifications are suppressed")
    func syncCoalescesPending() async throws {
        let old = card()
        let candidate = AppFixtures.candidate(sha: latest)
        let store = MemoryTaskStore(items: [old])
        let source = ScriptedSource(.success(PollBatch(candidates: [candidate])))
        let h = AppCoordinatorTests.Harness(store: store, connectors: FakeConnectorFactory(source: source))
        let app = h.coordinator
        await app.loadPersistedItems()
        await app.syncNow()
        try #require(app.items.count == 1)
        assertRefreshed(app.items[0], from: old, to: candidate.item)
        #expect(h.system.incoming.isEmpty && h.system.autoStarted.isEmpty)
        #expect(await store.seen[candidate.dedupeKey] == old.id)
        #expect(await store.items.count == 1)
        await app.loadPersistedItems()
        try #require(app.items.count == 1)
        assertRefreshed(app.items[0], from: old, to: candidate.item)
        await app.syncNow()
        #expect(app.items.count == 1 && app.items[0].reviewRound == 2)
        #expect(await store.usage.isEmpty)
    }

    @Test("Retry refreshes a failed card from older builds in either UI language without dispatching")
    func retryPersistedFailure() async throws {
        for message in legacyErrors {
            let old = card(failure: message)
            let new = detail(sha: latest)
            let store = MemoryTaskStore(items: [old])
            let h = AppCoordinatorTests.Harness(store: store,
                connectors: FakeConnectorFactory(fetcher: ScriptedFetcher(item: new)))
            let app = h.coordinator
            await app.loadPersistedItems()
            app.retryFailedItem(id: old.id)
            try #require(await eventually { app.requestedDetailItemID == old.id })
            try #require(app.items.count == 1)
            assertRefreshed(app.items[0], from: old, to: new)
            #expect(app.defaultPlan(for: app.items[0], engine: .aries).continuityMode == .continueSessionIncremental)
            #expect(await eventually { await store.items[old.id]?.payload == new.payload })
            #expect(await store.items.count == 1)
            #expect(await store.usage.isEmpty)
            #expect(h.system.incoming.isEmpty && h.system.autoStarted.isEmpty)
        }
    }

    @Test("Git head movement blocks the old dispatch, then only a second confirmation sends the new commit")
    func fetchRaceThenReconfirm() async throws {
        let old = card()
        let new = detail(sha: latest)
        let store = MemoryTaskStore(items: [old])
        let rpc = HeadRefreshService()
        let app = AppCoordinator(autoStart: false, settingsStore: InMemorySettingsStore(AppSettings(defaultEngine: .aries)),
            detector: StaticEnvironment(), taskStore: store,
            connectorFactory: FakeConnectorFactory(fetcher: ScriptedFetcher(item: new)),
            ariesBackend: AriesBackend(client: AriesClient(transport: rpc), runner: rpc),
            systemIntegration: RecordingSystemIntegration())
        defer { app.stopLifecycle() }
        await app.loadPersistedItems()
        var plan = app.defaultPlan(for: old)
        plan.targetDirectoryOverride = "/Users/dev/code/backend"
        await app.confirmAndRun(itemID: old.id, plan: plan)?.value
        #expect(await rpc.messages.isEmpty)
        #expect(await store.usage.isEmpty)
        await app.loadPersistedItems()
        try #require(app.items.first?.status == .failed)
        app.retryFailedItem(id: old.id)
        try #require(await eventually { app.requestedDetailItemID == old.id })
        try #require(app.items.first?.payload == new.payload)
        #expect(await rpc.messages.isEmpty)
        #expect(await store.usage.isEmpty)
        var refreshedPlan = app.defaultPlan(for: app.items[0])
        refreshedPlan.targetDirectoryOverride = "/Users/dev/code/backend"
        await app.confirmAndRun(itemID: old.id, plan: refreshedPlan)?.value
        let prompts = await rpc.messages
        try #require(prompts.count == 1)
        #expect(prompts[0].contains(latest) && prompts[0].contains(reviewed))
        #expect(!prompts[0].contains(stale))
        #expect(app.items.first?.sessionID == "review-1")
        #expect(await store.usage.count == 1)
    }

    @Test("Unrelated retry stays local, and a stale button cannot reopen completed history")
    func otherFailuresAndArchivedCards() {
        let other = card(failure: "Provider unavailable")
        let app = AppCoordinatorTests.Harness().coordinator
        app.items = [other]
        app.retryFailedItem(id: other.id)
        #expect(app.items[0].status == .pendingConfirmation)
        #expect(app.items[0].payload == other.payload)
        var completed = card(failure: legacyErrors[0])
        completed.status = .completed
        app.items = [completed]
        app.retryFailedItem(id: completed.id)
        #expect(app.items == [completed])
    }
}
