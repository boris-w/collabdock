import Foundation
import Testing
@testable import CollabDockCore

/// SPEC（实现前为红）：续聊复审沿用上一轮的 Lody agent 与模型。
///
/// 真实复现（2026-12-01）：第 1 轮用 Antigravity · Gemini 4 Neon 审过，第 2 轮确认卡片选「续聊原会话」时，
/// 模型下拉里只剩默认 agent（Claude Code）的模型。原因是 `findPreviousReview` 构造的上一轮上下文里
/// `model` 恒为 nil，也没有记录 agent。续聊同一个 Lody 会话（`lody session chat`）不能中途换 agent。
///
/// 这一组只管 Core：派发成功时把实际用的 agent / 模型记在卡片上，下一轮的上下文把它们带过去；
/// 另外复审策略的文案不再提「增量 / Diff」（#16/#18 起提示词只发用户模板）。
@Suite("SPEC — a continued re-review keeps the previous Lody agent and model (Core)")
struct ReReviewKeepsAgentSpecTests {
    private func lodyHandle(_ id: String) -> AgentSessionHandle {
        AgentSessionHandle(engine: .lody, sessionID: id, workspacePath: "/tmp/collabdock-fake-worktree", launchMode: .nativeBackgroundSession)
    }

    private func dispatchedResult(_ id: String) -> AgentRunResult {
        AgentRunResult(output: nil, sessionHandle: lodyHandle(id), rawOutputText: "", wasBackgroundDispatched: true)
    }

    private func request(_ item: CollaborationItem, plan: ExecutionPlan) -> ReviewExecutionRequest {
        ReviewExecutionRequest(
            item: item,
            plan: plan,
            preset: TaskPreset.defaults[0],
            ticket: ExecutionRunTicket(itemID: item.id),
            searchRoots: [],
            preferredLocalPath: nil
        )
    }

    // MARK: recording what was dispatched

    @Test("A successful dispatch records the Lody agent config and model it actually used, on the item and in the store")
    func dispatchRecordsAgentAndModel() async throws {
        let lody = FakeBackend()
        let store = InMemoryTaskStore()
        let service = ReviewExecutionService(backend: lody, store: store)
        lody.result = dispatchedResult("lody-1")
        let item = Fixtures.prItem(status: .pendingConfirmation)

        let outcome = try await service.execute(request(item, plan: ExecutionPlan(
            engine: .lody, model: "gemini-4-neon", lodyAgentConfig: "cfg-agy", launchMode: .nativeBackgroundSession
        )))

        guard case .backgroundDispatched(let tracked, _, _, _) = outcome else {
            Issue.record("expected .backgroundDispatched, got \(outcome)"); return
        }
        #expect(tracked.dispatchedLodyAgentConfig == "cfg-agy")
        #expect(tracked.dispatchedModel == "gemini-4-neon")
        let stored = try #require(await store.items[item.id])
        #expect(stored.dispatchedLodyAgentConfig == "cfg-agy")
        #expect(stored.dispatchedModel == "gemini-4-neon")
    }

    @Test("\"default\", empty or blank agent / model values are recorded as nil (they mean: whatever Lody picks)",
          arguments: [("default", "default"), ("", ""), ("   ", "  ")])
    func defaultValuesAreNotRecorded(agent: String, model: String) async throws {
        let lody = FakeBackend()
        let store = InMemoryTaskStore()
        let service = ReviewExecutionService(backend: lody, store: store)
        lody.result = dispatchedResult("lody-2")
        let item = Fixtures.prItem(status: .pendingConfirmation)

        let outcome = try await service.execute(request(item, plan: ExecutionPlan(
            engine: .lody, model: model, lodyAgentConfig: agent, launchMode: .nativeBackgroundSession
        )))

        guard case .backgroundDispatched(let tracked, _, _, _) = outcome else {
            Issue.record("expected .backgroundDispatched, got \(outcome)"); return
        }
        #expect(tracked.dispatchedLodyAgentConfig == nil)
        #expect(tracked.dispatchedModel == nil)
    }

    @Test("A plan without an agent config records no agent")
    func missingAgentConfigIsNil() async throws {
        let lody = FakeBackend()
        let service = ReviewExecutionService(backend: lody, store: InMemoryTaskStore())
        lody.result = dispatchedResult("lody-3")
        let item = Fixtures.prItem(status: .pendingConfirmation)

        let outcome = try await service.execute(request(item, plan: ExecutionPlan(
            engine: .lody, model: "opus", lodyAgentConfig: nil, launchMode: .nativeBackgroundSession
        )))

        guard case .backgroundDispatched(let tracked, _, _, _) = outcome else {
            Issue.record("expected .backgroundDispatched, got \(outcome)"); return
        }
        #expect(tracked.dispatchedLodyAgentConfig == nil)
        #expect(tracked.dispatchedModel == "opus")
    }

    @Test("A failed dispatch records nothing")
    func failedDispatchRecordsNothing() async throws {
        let lody = FakeBackend()
        let store = InMemoryTaskStore()
        let service = ReviewExecutionService(backend: lody, store: store)
        lody.executeError = AgentRunnerError.processFailed(exitCode: 1, stderr: "boom")
        let item = Fixtures.prItem(status: .pendingConfirmation)

        await #expect(throws: (any Error).self) {
            _ = try await service.execute(request(item, plan: ExecutionPlan(
                engine: .lody, model: "gemini-4-neon", lodyAgentConfig: "cfg-agy", launchMode: .nativeBackgroundSession
            )))
        }

        let stored = try #require(await store.items[item.id])
        #expect(stored.status == .failed)
        #expect(stored.dispatchedLodyAgentConfig == nil)
        #expect(stored.dispatchedModel == nil)
    }

    // MARK: carrying them into the next round

    @Test("findPreviousReview carries the previous round's Lody agent config and model")
    func previousReviewCarriesAgentAndModel() throws {
        var round1 = Fixtures.prItem(number: 42, headSHA: "1111111111111111111111111111111111111111", status: .draftReady)
        round1.sessionHandle = lodyHandle("lody-sess-1")
        round1.sessionID = "lody-sess-1"
        round1.dispatchedLodyAgentConfig = "cfg-agy"
        round1.dispatchedModel = "gemini-4-neon"
        let round2 = Fixtures.prItem(number: 42, headSHA: "2222222222222222222222222222222222222222", status: .pendingConfirmation)

        let prev = try #require(InboxSyncService.findPreviousReview(for: round2, in: [round1]))

        #expect(prev.engine == .lody)
        #expect(prev.sessionID == "lody-sess-1")
        #expect(prev.lodyAgentConfig == "cfg-agy")
        #expect(prev.model == "gemini-4-neon")
        #expect(prev.canContinueSameSession)
    }

    @Test("A previous round recorded before this change carries no agent and no model")
    func legacyPreviousRoundCarriesNothing() throws {
        var round1 = Fixtures.prItem(number: 42, headSHA: "1111111111111111111111111111111111111111", status: .completed)
        round1.sessionHandle = lodyHandle("lody-sess-1")
        let round2 = Fixtures.prItem(number: 42, headSHA: "2222222222222222222222222222222222222222", status: .pendingConfirmation)

        let prev = try #require(InboxSyncService.findPreviousReview(for: round2, in: [round1]))

        #expect(prev.lodyAgentConfig == nil)
        #expect(prev.model == nil)
    }

    // MARK: persistence compatibility

    @Test("Items and previous-review contexts saved before this change decode with nil agent / model; new values round-trip")
    func decodingCompatibility() throws {
        var item = Fixtures.prItem(status: .draftReady)
        item.dispatchedLodyAgentConfig = "cfg-agy"
        item.dispatchedModel = "gemini-4-neon"
        item.previousReview = PreviousReviewContext(
            previousItemID: "github:acme/backend#1:reviewRequested:aaaaaaa",
            reviewedHeadSHA: "aaaaaaa",
            reviewedAt: Date(timeIntervalSince1970: 1_800_000_000),
            engine: .lody,
            model: "gemini-4-neon",
            sessionID: "lody-sess-0",
            reviewRound: 1,
            lodyAgentConfig: "cfg-agy"
        )

        let roundTrip = try JSONDecoder().decode(CollaborationItem.self, from: JSONEncoder().encode(item))
        #expect(roundTrip.dispatchedLodyAgentConfig == "cfg-agy")
        #expect(roundTrip.dispatchedModel == "gemini-4-neon")
        #expect(roundTrip.previousReview?.lodyAgentConfig == "cfg-agy")

        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
        object.removeValue(forKey: "dispatchedLodyAgentConfig")
        object.removeValue(forKey: "dispatchedModel")
        var previous = try #require(object["previousReview"] as? [String: Any])
        previous.removeValue(forKey: "lodyAgentConfig")
        object["previousReview"] = previous
        let legacy = try JSONDecoder().decode(CollaborationItem.self, from: JSONSerialization.data(withJSONObject: object))

        #expect(legacy.id == item.id)
        #expect(legacy.dispatchedLodyAgentConfig == nil)
        #expect(legacy.dispatchedModel == nil)
        #expect(legacy.previousReview?.lodyAgentConfig == nil)
        #expect(legacy.previousReview?.model == "gemini-4-neon")
        #expect(legacy.previousReview?.sessionID == "lody-sess-0")
    }

    // MARK: strategy wording

    @Test("Re-review strategy names and descriptions describe templates, in English exactly")
    func strategyWordingEnglish() {
        #expect(ReviewContinuityMode.continueSessionIncremental.shortLabel(in: .en) == "Continue Session")
        #expect(ReviewContinuityMode.freshSessionIncremental.shortLabel(in: .en) == "New Session · Follow-up Template")
        #expect(ReviewContinuityMode.freshSessionFull.shortLabel(in: .en) == "New Session · First-Review Template")

        #expect(ReviewContinuityMode.continueSessionIncremental.displayName(in: .en)
            == "Continue the previous Lody session with your follow-up template (recommended)")
        #expect(ReviewContinuityMode.freshSessionIncremental.displayName(in: .en)
            == "Start a new Lody session with your follow-up template")
        #expect(ReviewContinuityMode.freshSessionFull.displayName(in: .en)
            == "Start a new Lody session with your first-review template")
    }

    @Test("No strategy text in either language talks about diffs or incremental changes")
    func strategyWordingHasNoDiffTalk() {
        let banned = ["Diff", "diff", "增量", "incremental", "Incremental"]
        for mode in ReviewContinuityMode.allCases {
            for language in [ResolvedLanguage.en, .zhHans] {
                for text in [mode.shortLabel(in: language), mode.displayName(in: language)] {
                    #expect(!banned.contains { text.contains($0) }, "\(mode) \(language): \(text)")
                    #expect(!text.isEmpty, "\(mode) \(language)")
                }
            }
        }
    }

    @Test("Chinese strategy names are translated")
    func strategyWordingChinese() {
        #expect(ReviewContinuityMode.continueSessionIncremental.shortLabel(in: .zhHans) == "续聊原会话")
        #expect(ReviewContinuityMode.freshSessionIncremental.shortLabel(in: .zhHans) == "新开会话 · 复审模板")
        #expect(ReviewContinuityMode.freshSessionFull.shortLabel(in: .zhHans) == "新开会话 · 首次审查模板")
    }
}
