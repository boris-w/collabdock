import Foundation
import Testing
@testable import CollabDockApp
@testable import CollabDockCore

/// SPEC（实现前为红）：App 层的 👀 生命周期（ADR-010：👀 只表示「审查进行中」）。
/// - 派发成功后记住 CollabDock 加的 👀；
/// - 撤掉的时机：你的回应落到 GitHub（状态对齐发现）、你在 CollabDock 里停止审查、卡片以其他方式结束（合并 / 关闭 / 手动完成 / 删除）；
/// - 撤掉成功（或已不存在 / 无权限 / 记录无效）后清掉记录；临时失败保留记录，下一次状态对齐时重试；
/// - 关掉 👀 开关后不再加新的，但已有的照样按规则撤掉。
@MainActor
@Suite("SPEC — App removes CollabDock's 👀 once the review lands, is stopped, or the card ends", .serialized)
struct StartReactionLifecycleAppSpecTests {
    private struct Harness {
        let store: MemoryTaskStore
        let connectors: FakeConnectorFactory
        let settingsStore: InMemorySettingsStore
        let coordinator: AppCoordinator

        @MainActor
        init(settings: AppSettings = AppSettings(), items: [CollaborationItem] = []) {
            store = MemoryTaskStore(items: items)
            connectors = FakeConnectorFactory()
            settingsStore = InMemorySettingsStore(settings)
            coordinator = AppCoordinator(
                autoStart: false,
                settingsStore: settingsStore,
                detector: StaticEnvironment(),
                taskStore: store,
                connectorFactory: connectors,
                backendFactory: QueueBackendFactory([ScriptedBackend()]),
                ariesBackend: .offlineForTesting,
                systemIntegration: RecordingSystemIntegration(),
                clock: FixedClock()
            )
            coordinator.items = items
        }
    }

    static let addedAt = Date(timeIntervalSince1970: 1_800_000_000)

    /// 已派发、带着 CollabDock 加的 👀 的卡片
    private func tracked(number: Int = 7, remote: RemoteSessionStatus = .running) -> CollaborationItem {
        var item = AppFixtures.prItem(number: number, sha: "abc1234", status: .draftReady)
        item.sessionHandle = AgentSessionHandle(engine: .lody, sessionID: "lody-sess-\(number)", workspacePath: "/tmp/collabdock-app-test-wt", launchMode: .nativeBackgroundSession)
        item.sessionID = "lody-sess-\(number)"
        item.remoteSessionStatus = remote
        item.startReaction = StartReactionRecord(
            collectionURL: URL(string: "https://api.github.com/repos/acme/backend/issues/\(number)/reactions")!,
            reactionID: 770 + number,
            addedAt: Self.addedAt
        )
        return item
    }

    private func status(_ reviews: [GitHubConnector.PRRemoteReviewEntry], state: String = "OPEN", merged: Bool = false) -> PRStatusBatchResult {
        PRStatusBatchResult(
            viewerLogin: "me",
            snapshots: [PRStateReconciler.key(repository: "acme/backend", number: 7): GitHubConnector.PRRemoteStatusSnapshot(
                repository: "acme/backend", number: 7, state: state, merged: merged, headRefOID: "abc1234", reviews: reviews
            )]
        )
    }

    private func myReview(_ state: String, secondsAfter: TimeInterval) -> GitHubConnector.PRRemoteReviewEntry {
        GitHubConnector.PRRemoteReviewEntry(state: state, authorLogin: "me", submittedAt: Self.addedAt.addingTimeInterval(secondsAfter), commitOID: "abc1234")
    }

    // MARK: adding

    @Test("A successful dispatch remembers the 👀 CollabDock added, on the card and in storage")
    func dispatchStoresRecord() async throws {
        let pr = AppFixtures.prItem(number: 7)
        let h = Harness(items: [pr])

        await h.coordinator.confirmAndRun(itemID: pr.id, plan: ExecutionPlan(engine: .lody, model: "default"))?.value

        let record = try #require(h.coordinator.items.first { $0.id == pr.id }?.startReaction)
        #expect(h.connectors.reactor.calls == [pr.id])
        #expect(await eventually { await h.store.items[pr.id]?.startReaction == record })
    }

    // MARK: stopping

    @Test("Stopping the review removes the 👀 and forgets it")
    func stopRemoves() async {
        let item = tracked()
        let h = Harness(items: [item])

        h.coordinator.cancelRunningItem(id: item.id)

        #expect(await eventually { h.connectors.reactor.removals == [.init(itemID: item.id, reactionID: 777)] })
        #expect(await eventually { h.coordinator.items.first?.startReaction == nil })
        #expect(await eventually { await h.store.items[item.id]?.startReaction == nil })
    }

    @Test("Stop & reconfigure removes the 👀 too")
    func stopAndReconfigureRemoves() async {
        let item = tracked()
        let h = Harness(items: [item])

        h.coordinator.stopAndReconfigureItem(id: item.id)

        #expect(await eventually { h.connectors.reactor.removals.map(\.reactionID) == [777] })
    }

    @Test("Even with the 👀 switch off, an existing 👀 is still removed when you stop")
    func switchOffStillCleansUp() async {
        var settings = AppSettings()
        settings.markReviewStartWithReaction = false
        let item = tracked()
        let h = Harness(settings: settings, items: [item])

        h.coordinator.cancelRunningItem(id: item.id)

        #expect(await eventually { h.connectors.reactor.removals.map(\.reactionID) == [777] })
    }

    // MARK: the card ends

    @Test("Marking the card done removes the 👀")
    func markDoneRemoves() async {
        let item = tracked(remote: .completed)
        let h = Harness(items: [item])

        h.coordinator.markItemCompleted(id: item.id)

        #expect(await eventually { h.connectors.reactor.removals.map(\.reactionID) == [777] })
        #expect(await eventually { h.coordinator.items.first?.startReaction == nil })
    }

    @Test("Deleting the card removes the 👀")
    func deleteRemoves() async {
        let item = tracked(remote: .completed)
        let h = Harness(items: [item])

        h.coordinator.deleteItem(id: item.id)

        #expect(await eventually { h.connectors.reactor.removals == [.init(itemID: item.id, reactionID: 777)] })
    }

    @Test("A merged PR is archived and its 👀 removed")
    func mergedRemoves() async {
        let item = tracked(remote: .completed)
        let h = Harness(items: [item])
        h.connectors.status.result = status([], state: "MERGED", merged: true)

        await h.coordinator.reconcileInboxGitHubPRStates(force: true)

        #expect(h.coordinator.items.first?.completionReason == .prMerged)
        #expect(await eventually { h.connectors.reactor.removals.map(\.reactionID) == [777] })
        #expect(await eventually { h.coordinator.items.first?.startReaction == nil })
    }

    // MARK: your review lands

    @Test("Your comment-only or request-changes review after the 👀 removes it; the card stays in the inbox",
          arguments: ["COMMENTED", "CHANGES_REQUESTED"])
    func reviewLandsRemoves(state: String) async {
        let item = tracked(remote: .completed)
        let h = Harness(items: [item])
        h.connectors.status.result = status([myReview(state, secondsAfter: 90)])

        await h.coordinator.reconcileInboxGitHubPRStates(force: true)

        #expect(await eventually { h.connectors.reactor.removals.map(\.reactionID) == [777] }, "\(state)")
        #expect(await eventually { h.coordinator.items.first?.startReaction == nil }, "\(state)")
        #expect(h.coordinator.items.first?.status.isInboxActive == true, "\(state)")
        #expect(await eventually { await h.store.items[item.id]?.startReaction == nil }, "\(state)")
    }

    @Test("A review from before the 👀 (an earlier round) does not remove this round's 👀")
    func earlierReviewKeeps() async throws {
        let item = tracked(remote: .completed)
        let h = Harness(items: [item])
        h.connectors.status.result = status([myReview("CHANGES_REQUESTED", secondsAfter: -600)])

        await h.coordinator.reconcileInboxGitHubPRStates(force: true)
        try await Task.sleep(nanoseconds: 200_000_000)

        #expect(h.connectors.reactor.removals.isEmpty)
        #expect(h.coordinator.items.first?.startReaction != nil)
    }

    // MARK: transient failures

    @Test("A transient failure keeps the record; the next status pass retries it, even for an archived card")
    func transientFailureRetries() async throws {
        let item = tracked(remote: .completed)
        let h = Harness(items: [item])
        h.connectors.reactor.removalOutcome = .retryLater

        h.coordinator.markItemCompleted(id: item.id)
        #expect(await eventually { h.connectors.reactor.removals.count == 1 })
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(h.coordinator.items.first?.startReaction != nil, "kept for a retry")

        h.connectors.reactor.removalOutcome = .removed
        await h.coordinator.reconcileInboxGitHubPRStates(force: true)

        #expect(await eventually { h.connectors.reactor.removals.count == 2 })
        #expect(await eventually { h.coordinator.items.first?.startReaction == nil })
    }
}
