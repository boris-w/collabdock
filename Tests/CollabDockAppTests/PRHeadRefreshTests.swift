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

/// Delay a real app sync or a single-card retry until the local state has changed.
private actor PausedPRSource: CollaborationSource, PullRequestFetching {
    nonisolated let platform: PlatformKind = .github
    let next: PolledCollaborationCandidate
    private(set) var calls = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false
    init(next: PolledCollaborationCandidate) { self.next = next }
    private func pause() async {
        calls += 1
        if !released { await withCheckedContinuation { waiting.append($0) } }
    }
    func resume() {
        released = true
        for continuation in waiting { continuation.resume() }
        waiting.removeAll()
    }
    func fetchPullRequest(reference: String) async throws -> CollaborationItem {
        await pause()
        return next.item
    }
    func poll(_ request: PollRequest) async throws -> PollBatch {
        await pause()
        return PollBatch(candidates: [next])
    }
}

private struct PausedConnectors: ConnectorFactory {
    let source: PausedPRSource
    func makeSource(context: ConnectorBuildContext) -> (any CollaborationSource)? { source }
    func makePRFetcher(context: ConnectorBuildContext) -> (any PullRequestFetching)? { source }
    func makePRStatusQuery(context: ConnectorBuildContext) -> (any PRStatusQuerying)? { nil }
    func makePRReactor(context: ConnectorBuildContext) -> (any PullRequestReacting)? { nil }
    func makeAuthoredPRFetcher(context: ConnectorBuildContext) -> (any AuthoredPullRequestFetching)? { nil }
}

extension PRHeadRefreshTests {
    @Test("A failed, malformed or unrelated refresh cannot open the stale card, even on a second retry")
    func retryFailuresRemainRecoverable() async throws {
        for bad in [nil, detail(sha: latest, number: 8), detail(sha: "incomplete")] {
            let old = card(failure: legacyErrors[0])
            let store = MemoryTaskStore(items: [old])
            let h = AppCoordinatorTests.Harness(store: store,
                connectors: FakeConnectorFactory(fetcher: ScriptedFetcher(item: bad)))
            let app = h.coordinator
            await app.loadPersistedItems()
            for _ in 0..<2 {
                await app.retryFailedItem(id: old.id)?.value
                #expect(app.requestedDetailItemID == nil)
                #expect(app.items.first?.status == .failed)
                #expect(app.items.first?.payload == old.payload)
                #expect(app.items.first?.previousReview == old.previousReview)
                #expect(await store.items[old.id]?.status == .failed)
            }
            let recovered = AppCoordinatorTests.Harness(store: store,
                connectors: FakeConnectorFactory(fetcher: ScriptedFetcher(item: detail(sha: latest)))).coordinator
            await recovered.loadPersistedItems()
            await recovered.retryFailedItem(id: old.id)?.value
            #expect(recovered.items.first?.payload == detail(sha: latest).payload)
            #expect(recovered.items.first?.status == .pendingConfirmation)
        }
    }

    @Test("Stale retry cannot double-fetch or resurrect a deleted item")
    func deleteDuringRetry() async throws {
        let old = card(failure: legacyErrors[1])
        let store = MemoryTaskStore(items: [old])
        let source = PausedPRSource(next: AppFixtures.candidate(sha: latest))
        let app = AppCoordinator(autoStart: false, settingsStore: InMemorySettingsStore(), detector: StaticEnvironment(),
            taskStore: store, connectorFactory: PausedConnectors(source: source),
            ariesBackend: .offlineForTesting, systemIntegration: RecordingSystemIntegration())
        await app.loadPersistedItems()
        let first = app.retryFailedItem(id: old.id)
        let second = app.retryFailedItem(id: old.id)
        #expect(await eventually { await source.calls > 0 })
        app.deleteItem(id: old.id)
        #expect(await eventually { await store.items.isEmpty })
        await source.resume()
        await first?.value
        await second?.value
        #expect(await source.calls == 1)
        #expect(app.items.isEmpty)
        #expect(app.requestedDetailItemID == nil)
        #expect(await store.items.isEmpty)
    }

    @Test("A late sync response cannot rewind a card already being reviewed")
    func syncDuringDispatch() async throws {
        let old = card()
        let store = MemoryTaskStore(items: [old])
        let source = PausedPRSource(next: AppFixtures.candidate(sha: latest))
        let app = AppCoordinator(autoStart: false, settingsStore: InMemorySettingsStore(), detector: StaticEnvironment(),
            taskStore: store, connectorFactory: PausedConnectors(source: source),
            ariesBackend: .offlineForTesting, systemIntegration: RecordingSystemIntegration())
        await app.loadPersistedItems()
        let work = Task { await app.syncNow() }
        #expect(await eventually { await source.calls > 0 })
        var running = old
        running.status = .running
        app.items = [running]
        try await store.upsertItem(running)
        await source.resume()
        await work.value
        #expect(app.items == [running])
        #expect(await store.items[old.id] == running)
    }

    @Test("A write failure must not display a refreshed card as ready")
    func retryStorageError() async {
        let old = card(failure: legacyErrors[1])
        let store = MemoryTaskStore(items: [old])
        await store.fail(.upsertItem)
        let app = AppCoordinatorTests.Harness(store: store, connectors: FakeConnectorFactory(
            fetcher: ScriptedFetcher(item: detail(sha: latest)))).coordinator
        await app.loadPersistedItems()
        await app.retryFailedItem(id: old.id)?.value
        #expect(app.lastSystemNotice != nil)
        #expect(app.requestedDetailItemID == nil)
        #expect(app.items.first?.status == .failed)
        #expect(await store.items[old.id] == old)
    }
}

extension PRHeadRefreshTests {
    @Test("Select the latest snapshot within a PR without changing the relative order of other cards")
    func newestPerPR() async throws {
        let old = card()
        let older = AppFixtures.candidate(sha: String(repeating: "d", count: 40))
        let other = AppFixtures.candidate(number: 8, sha: reviewed)
        let newest = AppFixtures.candidate(sha: latest)
        let last = AppFixtures.candidate(number: 9, sha: latest)
        for batch in [[older, other, newest, last], [newest, other, older, last]] {
            let store = MemoryTaskStore(items: [old])
            let source = ScriptedSource(.success(PollBatch(candidates: batch)))
            let h = AppCoordinatorTests.Harness(store: store, connectors: FakeConnectorFactory(source: source))
            await h.coordinator.loadPersistedItems()
            await h.coordinator.syncNow()
            let cards = h.coordinator.items
            #expect(cards.map(\.id) == [other.item.id, last.item.id, old.id])
            #expect(cards.last?.payload == newest.item.payload)
            #expect(await store.items[old.id]?.payload == newest.item.payload)
            #expect(await store.seen[newest.dedupeKey] == old.id)
            #expect(h.system.incoming.count == 2)
        }
    }

    @Test("When a snapshot cannot be saved its event must not be lost")
    func pendingUpdateStorageFailure() async {
        let old = card()
        let candidate = AppFixtures.candidate(sha: latest)
        let store = MemoryTaskStore(items: [old])
        await store.fail(.upsertItem)
        let source = ScriptedSource(.success(PollBatch(candidates: [candidate])))
        let h = AppCoordinatorTests.Harness(store: store, connectors: FakeConnectorFactory(source: source))
        await h.coordinator.loadPersistedItems()
        await h.coordinator.syncNow()
        #expect(h.coordinator.items == [old])
        #expect(await store.items[old.id] == old)
        #expect(await store.seen[candidate.dedupeKey] == nil)
        #expect(h.coordinator.lastSyncError != nil || h.coordinator.lastSystemNotice != nil)
    }
}
